package file

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"net/http"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/minio/minio-go/v7"
	"github.com/minio/minio-go/v7/pkg/credentials"

	"luma/backend/internal/config"
	"luma/backend/internal/middleware"
)

// iOS limits plaintext to 20 MiB. The v4 AES-GCM combined encoding adds
// a 12-byte nonce and a 16-byte tag. Only apply this limit to new tickets.
const maxCiphertextSize = (20 << 20) + 12 + 16

const (
	maxTransfers        = 8
	maxAccountTransfers = 2
	maxOpenTickets      = 32
	transferTimeout     = 5 * time.Minute
	storageTimeout      = 30 * time.Second
)

var errInactiveActor = errors.New("attachment request identity is no longer active")

func lockActiveDevice(ctx context.Context, tx pgx.Tx, identity middleware.Identity) error {
	err := middleware.LockActiveDevice(ctx, tx, identity)
	if errors.Is(err, pgx.ErrNoRows) {
		return errInactiveActor
	}
	return err
}

// Track only active requests. One account cannot occupy every slot.
var transfers = struct {
	sync.Mutex
	accounts map[string]int
	active   int
}{accounts: make(map[string]int)}

func beginTransfer(w http.ResponseWriter, r *http.Request, timeout time.Duration) (context.Context, func()) {
	account := middleware.Current(r).UserID
	transfers.Lock()
	if transfers.active == maxTransfers || transfers.accounts[account] == maxAccountTransfers {
		transfers.Unlock()
		w.Header().Set("Retry-After", "5")
		middleware.Fail(w, r, 503, "file_transfer_busy")
		return nil, nil
	}
	transfers.active++
	transfers.accounts[account]++
	transfers.Unlock()
	deadline := time.Now().Add(timeout)
	ctx, cancel := context.WithDeadline(r.Context(), deadline)
	controller := http.NewResponseController(w)
	// Leave time to return an error even when the upload read times out.
	_ = controller.SetWriteDeadline(deadline.Add(5 * time.Second))
	if r.Method == http.MethodPut {
		_ = controller.SetReadDeadline(deadline)
	}
	return ctx, func() {
		cancel()
		transfers.Lock()
		transfers.active--
		transfers.accounts[account]--
		if transfers.accounts[account] == 0 {
			delete(transfers.accounts, account)
		}
		transfers.Unlock()
	}
}

type Service struct {
	DB      *pgxpool.Pool
	Storage Storage
}

func (s Service) CheckStorage(ctx context.Context) error {
	if s.Storage == nil {
		return errors.New("object storage unavailable")
	}
	return s.Storage.Check(ctx)
}

func New(c config.Config, db *pgxpool.Pool) (Service, error) {
	s := Service{DB: db}
	if c.LocalStorageDir != "" {
		local, err := NewLocalStorage(c.LocalStorageDir)
		s.Storage = local
		return s, err
	}
	if c.S3Endpoint == "" {
		return s, nil
	}
	client, e := minio.New(c.S3Endpoint, &minio.Options{Creds: credentials.NewStaticV4(c.S3AccessKey, c.S3SecretKey, ""), Secure: c.S3Secure})
	if e == nil {
		s.Storage = S3Storage{Client: client, Bucket: c.S3Bucket}
	}
	return s, e
}
func (s Service) ready(w http.ResponseWriter, r *http.Request) bool {
	if s.Storage == nil {
		middleware.Fail(w, r, 503, "object_storage_unconfigured")
		return false
	}
	return true
}
func (s Service) Init(w http.ResponseWriter, r *http.Request) {
	if !s.ready(w, r) {
		return
	}
	ctx, finish := beginTransfer(w, r, storageTimeout)
	if finish == nil {
		return
	}
	defer finish()
	var in struct {
		CiphertextSize int64  `json:"ciphertextSize"`
		CiphertextHash string `json:"ciphertextHash"`
	}
	if !middleware.Decode(w, r, &in) {
		return
	}
	hash, e := base64.RawURLEncoding.DecodeString(in.CiphertextHash)
	if e != nil || len(hash) != 32 || in.CiphertextSize < 1 || in.CiphertextSize > maxCiphertextSize {
		middleware.Fail(w, r, 400, "invalid_ciphertext_metadata")
		return
	}
	id := uuid.NewString()
	key := "ciphertext/" + id
	identity := middleware.Current(r)
	account := identity.UserID
	var full bool
	e = pgx.BeginTxFunc(ctx, s.DB, pgx.TxOptions{IsoLevel: pgx.ReadCommitted}, func(tx pgx.Tx) error {
		// Serialize ticket creation for the account across API processes. The
		// next statement sees reservations committed by any earlier creator.
		lockKey := sha256.Sum256([]byte("luma.file.ticket-owner.v1\n" + account))
		if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock($1)", int64(binary.BigEndian.Uint64(lockKey[:8]))); err != nil {
			return err
		}
		if err := lockActiveDevice(ctx, tx, identity); err != nil {
			return err
		}
		tag, err := tx.Exec(ctx, `INSERT INTO attachments(id,owner_user_id,object_key,ciphertext_size,ciphertext_hash)
			SELECT $1::uuid,$2::uuid,$3::text,$4::bigint,$5::bytea WHERE NOT EXISTS (
				SELECT 1 FROM attachments WHERE owner_user_id=$2 AND message_id IS NULL
				AND status IN ('pending','stored','verified') LIMIT 1 OFFSET $6
			)`, id, account, key, in.CiphertextSize, hash, maxOpenTickets-1)
		full = tag.RowsAffected() == 0
		return err
	})
	if !lookupOK(w, r, e) {
		return
	}
	if full {
		w.Header().Set("Retry-After", "60")
		middleware.Fail(w, r, 429, "too_many_open_uploads")
		return
	}
	middleware.JSON(w, 201, map[string]any{"attachmentID": id, "uploadPath": "/v1/files/" + id + "/upload", "expiresIn": 300})
}

func validID(w http.ResponseWriter, r *http.Request, id string) bool {
	if len(id) != 36 || uuid.Validate(id) != nil {
		middleware.Fail(w, r, 400, "invalid_attachment_id")
		return false
	}
	return true
}

// Do not turn a transient lookup failure into a missing ticket. The iOS
// client replaces its upload ticket on 404/409 and reuses it on 503.
func lookupOK(w http.ResponseWriter, r *http.Request, err error) bool {
	if err == nil {
		return true
	}
	switch {
	case errors.Is(err, errInactiveActor):
		middleware.Fail(w, r, 403, "forbidden")
	case errors.Is(err, pgx.ErrNoRows):
		middleware.Fail(w, r, 404, "not_found")
	default:
		middleware.Fail(w, r, 503, "storage_unavailable")
	}
	return false
}

func (s Service) Upload(w http.ResponseWriter, r *http.Request) {
	if !s.ready(w, r) || !validID(w, r, r.PathValue("id")) {
		return
	}
	ctx, finish := beginTransfer(w, r, transferTimeout)
	if finish == nil {
		return
	}
	defer finish()
	identity := middleware.Current(r)
	id, me := r.PathValue("id"), identity.UserID
	var key, status string
	var size int64
	var expected []byte
	var expired bool
	err := s.DB.QueryRow(ctx, `SELECT object_key,ciphertext_size,ciphertext_hash,status,
		created_at < now()-interval '5 minutes' FROM attachments
		WHERE id=$1 AND owner_user_id=$2 AND message_id IS NULL AND status IN ('pending','stored','verified')`, id, me).Scan(&key, &size, &expected, &status, &expired)
	if !lookupOK(w, r, err) {
		return
	}
	if status == "pending" && expired {
		middleware.Fail(w, r, 404, "upload_expired")
		return
	}
	if r.ContentLength != size {
		middleware.Fail(w, r, 400, "size_mismatch")
		return
	}
	staged, err := s.Storage.newUpload()
	if err != nil {
		middleware.Fail(w, r, 503, "object_storage_unavailable")
		return
	}
	defer staged.discard()
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(staged, h), http.MaxBytesReader(w, r.Body, size))
	if err != nil {
		var storageErr *os.PathError
		var sizeErr *http.MaxBytesError
		switch {
		case errors.As(err, &storageErr):
			middleware.Fail(w, r, 503, "object_storage_unavailable")
		case errors.As(err, &sizeErr):
			middleware.Fail(w, r, 400, "size_mismatch")
		default:
			middleware.Fail(w, r, 503, "upload_interrupted")
		}
		return
	}
	if n != size {
		middleware.Fail(w, r, 400, "size_mismatch")
		return
	}
	if !bytes.Equal(h.Sum(nil), expected) {
		middleware.Fail(w, r, 400, "ciphertext_mismatch")
		return
	}
	// Take the row lock only after the client finished streaming. Concurrent
	// deletes, retries and the reaper must serialize with object publication.
	ctx, cancel := context.WithTimeout(ctx, storageTimeout)
	defer cancel()
	err = pgx.BeginTxFunc(ctx, s.DB, pgx.TxOptions{IsoLevel: pgx.ReadCommitted}, func(tx pgx.Tx) error {
		if err := lockActiveDevice(ctx, tx, identity); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `SELECT status FROM attachments WHERE id=$1 AND owner_user_id=$2 AND message_id IS NULL
			AND status IN ('pending','stored','verified') FOR UPDATE`, id, me).Scan(&status); err != nil {
			return err
		}
		// A previous publication may have survived a failed COMMIT, even when
		// the row is still pending. Never replace a matching object on retry.
		err := s.verifyStoredObject(ctx, key, size, expected)
		switch {
		case err == nil:
			if err := s.Storage.syncPublished(); err != nil {
				return err
			}
		case errors.Is(err, os.ErrNotExist), errors.Is(err, errObjectDamaged):
			if err := s.Storage.publish(ctx, key, staged, size); err != nil {
				return err
			}
		default:
			return err
		}
		if status == "pending" {
			_, err := tx.Exec(ctx, "UPDATE attachments SET status='stored' WHERE id=$1 AND owner_user_id=$2", id, me)
			return err
		}
		return nil
	})
	if errors.Is(err, pgx.ErrNoRows) {
		middleware.Fail(w, r, 409, "upload_expired")
		return
	}
	// Keep the object on ambiguous outcomes so the owner can retry.
	if !lookupOK(w, r, err) {
		return
	}
	w.WriteHeader(204)
}

func (s Service) Complete(w http.ResponseWriter, r *http.Request) {
	if !s.ready(w, r) {
		return
	}
	ctx, finish := beginTransfer(w, r, storageTimeout)
	if finish == nil {
		return
	}
	defer finish()
	var in struct {
		AttachmentID string `json:"attachmentID"`
	}
	if !middleware.Decode(w, r, &in) {
		return
	}
	if !validID(w, r, in.AttachmentID) {
		return
	}
	identity := middleware.Current(r)
	me := identity.UserID
	var objectErr error
	err := pgx.BeginTxFunc(ctx, s.DB, pgx.TxOptions{IsoLevel: pgx.ReadCommitted}, func(tx pgx.Tx) error {
		if err := lockActiveDevice(ctx, tx, identity); err != nil {
			return err
		}
		var key, status string
		var size int64
		var expected []byte
		if err := tx.QueryRow(ctx, `SELECT object_key,ciphertext_size,ciphertext_hash,status FROM attachments
			WHERE id=$1 AND owner_user_id=$2 AND status IN ('pending','stored','verified') FOR UPDATE`,
			in.AttachmentID, me).Scan(&key, &size, &expected, &status); err != nil {
			return err
		}
		objectErr = s.verifyStoredObject(ctx, key, size, expected)
		if objectErr == nil {
			objectErr = s.Storage.syncPublished()
		}
		if objectErr != nil || status == "verified" {
			return objectErr
		}
		_, err := tx.Exec(ctx, "UPDATE attachments SET status='verified' WHERE id=$1 AND owner_user_id=$2", in.AttachmentID, me)
		return err
	})
	if objectErr != nil {
		failObject(w, r, objectErr)
		return
	}
	if !lookupOK(w, r, err) {
		return
	}
	w.WriteHeader(204)
}

// CheckForSend runs after exact-message deduplication. Keep the attachment
// locks until the caller commits the message, so deletion and reclamation
// cannot race the check. Physical storage itself is not part of the SQL tx.
func (s Service) CheckForSend(w http.ResponseWriter, r *http.Request, tx pgx.Tx, ids []string) bool {
	if !s.ready(w, r) {
		return false
	}
	ctx, finish := beginTransfer(w, r, storageTimeout)
	if finish == nil {
		return false
	}
	defer finish()
	for _, id := range ids {
		var key string
		var size int64
		var digest []byte
		err := tx.QueryRow(ctx, `SELECT object_key,ciphertext_size,ciphertext_hash FROM attachments
            WHERE id=$1 AND owner_user_id=$2 AND message_id IS NULL
            AND status IN ('complete','verified') FOR UPDATE`, id, middleware.Current(r).UserID).Scan(&key, &size, &digest)
		if errors.Is(err, pgx.ErrNoRows) {
			middleware.Fail(w, r, 400, "invalid_attachment")
			return false
		}
		if !lookupOK(w, r, err) {
			return false
		}
		if err := s.verifyStoredObject(ctx, key, size, digest); err != nil {
			failObject(w, r, err)
			return false
		}
	}
	return true
}

func (s Service) verifyStoredObject(ctx context.Context, key string, size int64, expected []byte) error {
	obj, err := s.Storage.Open(ctx, key)
	if err != nil {
		return err
	}
	defer obj.Close()
	if obj.size != size {
		return errObjectDamaged
	}
	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(obj, size+1))
	if err != nil {
		return err
	}
	if n != size || !bytes.Equal(h.Sum(nil), expected) {
		return errObjectDamaged
	}
	return nil
}

func failObject(w http.ResponseWriter, r *http.Request, err error) {
	switch {
	case errors.Is(err, os.ErrNotExist):
		middleware.Fail(w, r, 503, "object_missing")
	case errors.Is(err, errObjectDamaged):
		middleware.Fail(w, r, 503, "ciphertext_mismatch")
	default:
		middleware.Fail(w, r, 503, "object_storage_unavailable")
	}
}
func (s Service) Download(w http.ResponseWriter, r *http.Request) {
	if _, _, ok := s.authorized(w, r); !ok {
		return
	}
	middleware.JSON(w, 200, map[string]any{"downloadPath": "/v1/files/" + r.PathValue("id") + "/content"})
}
func (s Service) authorized(w http.ResponseWriter, r *http.Request) (string, int64, bool) {
	if !s.ready(w, r) || !validID(w, r, r.PathValue("id")) {
		return "", 0, false
	}
	id := r.PathValue("id")
	me := middleware.Current(r).UserID
	var key string
	var size int64
	e := s.DB.QueryRow(r.Context(), `SELECT a.object_key,a.ciphertext_size FROM attachments a
		LEFT JOIN messages m ON m.id=a.message_id AND m.deleted_at IS NULL
		LEFT JOIN conversation_members cm ON cm.conversation_id=m.conversation_id AND cm.user_id=$2
		WHERE a.id=$1 AND a.status IN ('complete','verified') AND
		(a.owner_user_id=$2 OR (cm.user_id IS NOT NULL AND EXISTS (
			SELECT 1 FROM friendships f WHERE f.user_a=LEAST($2::uuid,a.owner_user_id)
			AND f.user_b=GREATEST($2::uuid,a.owner_user_id)
		) AND NOT EXISTS (
			SELECT 1 FROM blocks b WHERE (b.blocker=$2 AND b.blocked=a.owner_user_id)
			OR (b.blocker=a.owner_user_id AND b.blocked=$2)
		)))`, id, me).Scan(&key, &size)
	if !lookupOK(w, r, e) {
		return "", 0, false
	}
	return key, size, true
}
func (s Service) Content(w http.ResponseWriter, r *http.Request) {
	ctx, finish := beginTransfer(w, r, transferTimeout)
	if finish == nil {
		return
	}
	defer finish()
	key, size, ok := s.authorized(w, r.WithContext(ctx))
	if !ok {
		return
	}
	obj, e := s.Storage.Open(ctx, key)
	if e != nil {
		failObject(w, r, e)
		return
	}
	defer obj.Close()
	if obj.size != size {
		failObject(w, r, errObjectDamaged)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Disposition", "attachment; filename=encrypted.bin")
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	w.Header().Set("Cache-Control", "private, no-store")
	if _, e := io.CopyN(w, obj, size); e != nil {
		// Once bytes were sent, close the stream rather than append JSON to a
		// partial ciphertext or allow an apparently complete 200 response.
		panic(http.ErrAbortHandler)
	}
}
func (s Service) Delete(w http.ResponseWriter, r *http.Request) {
	if !s.ready(w, r) || !validID(w, r, r.PathValue("id")) {
		return
	}
	ctx, finish := beginTransfer(w, r, storageTimeout)
	if finish == nil {
		return
	}
	defer finish()
	id := r.PathValue("id")
	identity := middleware.Current(r)
	me := identity.UserID
	var key string
	e := pgx.BeginTxFunc(ctx, s.DB, pgx.TxOptions{IsoLevel: pgx.ReadCommitted}, func(tx pgx.Tx) error {
		if err := lockActiveDevice(ctx, tx, identity); err != nil {
			return err
		}
		return tx.QueryRow(ctx, "UPDATE attachments SET status='deleted' WHERE id=$1 AND owner_user_id=$2 RETURNING object_key", id, me).Scan(&key)
	})
	if !lookupOK(w, r, e) {
		return
	}
	if e = s.Storage.Delete(ctx, key); e != nil {
		middleware.Fail(w, r, 503, "object_storage_unavailable")
		return
	}
	_, e = s.DB.Exec(ctx, "DELETE FROM attachments WHERE id=$1 AND owner_user_id=$2 AND status='deleted'", id, me)
	if e != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	w.WriteHeader(204)
}

const cleanupBatchSize = 512

type cleanupItem struct {
	id        pgtype.UUID
	key       string
	createdAt pgtype.Timestamptz
}

// Claim and revoke access in one bounded statement. UPDATE RETURNING does
// not guarantee order, so sort its result before advancing the page cursor.
func (s Service) claimStale(ctx context.Context, until time.Time, after cleanupItem) ([]cleanupItem, error) {
	queryCtx, cancel := context.WithTimeout(ctx, storageTimeout)
	defer cancel()
	rows, err := s.DB.Query(queryCtx, `WITH stale AS (
		SELECT id, object_key, created_at, status FROM attachments
		WHERE created_at <= $1::timestamptz
		AND ($2::timestamptz IS NULL OR (created_at, id) > ($2, $3::uuid))
		AND (status='deleted' OR (status IN ('pending','stored') AND created_at < $1-interval '10 minutes')
			OR (status='verified' AND message_id IS NULL AND created_at < $1-interval '24 hours'))
		ORDER BY created_at, id LIMIT $4 FOR UPDATE SKIP LOCKED
	), claimed AS (
		UPDATE attachments a SET status='deleted' FROM stale
		WHERE a.id=stale.id AND stale.status<>'deleted' RETURNING a.id, a.object_key, a.created_at
	) SELECT id, object_key, created_at FROM claimed
	  UNION ALL SELECT id, object_key, created_at FROM stale WHERE status='deleted'
	  ORDER BY created_at, id`,
		until, after.createdAt, after.id, cleanupBatchSize)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (cleanupItem, error) {
		var i cleanupItem
		err := row.Scan(&i.id, &i.key, &i.createdAt)
		return i, err
	})
}

// Reconcile is safe to repeat after interruption: access is revoked by the DB
// tombstone first, then orphaned ciphertext objects are removed.
func (s Service) Reconcile(ctx context.Context) error {
	if s.Storage == nil {
		return nil
	}
	var cleanupErr error
	if local, ok := s.Storage.(LocalStorage); ok {
		cleanupErr = local.discardAbandonedUploads(ctx)
	}

	// Use a fixed database clock for the sweep. Never hold a connection
	// while deleting objects, or revisit failed rows until the next sweep.
	var until time.Time
	queryCtx, cancel := context.WithTimeout(ctx, storageTimeout)
	err := s.DB.QueryRow(queryCtx, "SELECT now()").Scan(&until)
	cancel()
	if err != nil {
		return err
	}
	var after cleanupItem
	for {
		items, err := s.claimStale(ctx, until, after)
		if err != nil {
			return err
		}
		var deleted []pgtype.UUID
		for _, i := range items {
			if err := ctx.Err(); err != nil {
				return err
			}
			deleteCtx, cancel := context.WithTimeout(ctx, storageTimeout)
			err := s.Storage.Delete(deleteCtx, i.key)
			cancel()
			if err != nil {
				cleanupErr = err
				continue
			}
			deleted = append(deleted, i.id)
		}
		if len(deleted) > 0 {
			queryCtx, cancel := context.WithTimeout(ctx, storageTimeout)
			_, err := s.DB.Exec(queryCtx, "DELETE FROM attachments WHERE id = ANY($1::uuid[]) AND status='deleted'", deleted)
			cancel()
			if err != nil {
				return err
			}
		}
		if len(items) < cleanupBatchSize {
			return cleanupErr
		}
		after = items[len(items)-1]
	}
}
