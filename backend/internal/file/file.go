package file

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"io"
	"net/http"
	"os"
	"strconv"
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

// Bound the number of simultaneous staging files and storage streams across
// clients. Do not queue an unbounded number of handlers waiting for a slot.
var transfers = make(chan struct{}, 8)

func beginTransfer(w http.ResponseWriter, r *http.Request) (context.Context, func()) {
	select {
	case transfers <- struct{}{}:
	default:
		w.Header().Set("Retry-After", "5")
		middleware.Fail(w, r, 503, "file_transfer_busy")
		return nil, nil
	}
	deadline := time.Now().Add(5 * time.Minute)
	ctx, cancel := context.WithDeadline(r.Context(), deadline)
	controller := http.NewResponseController(w)
	// Leave time to return an error even when the upload read times out.
	_ = controller.SetWriteDeadline(deadline.Add(5 * time.Second))
	if r.Method == http.MethodPut {
		_ = controller.SetReadDeadline(deadline)
	}
	return ctx, func() {
		cancel()
		<-transfers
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
	_, e = s.DB.Exec(r.Context(), "INSERT INTO attachments(id,owner_user_id,object_key,ciphertext_size,ciphertext_hash) VALUES($1,$2,$3,$4,$5)", id, middleware.Current(r).UserID, key, in.CiphertextSize, hash)
	if e != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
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
	if errors.Is(err, pgx.ErrNoRows) {
		middleware.Fail(w, r, 404, "not_found")
	} else {
		middleware.Fail(w, r, 503, "storage_unavailable")
	}
	return false
}

func (s Service) Upload(w http.ResponseWriter, r *http.Request) {
	if !s.ready(w, r) || !validID(w, r, r.PathValue("id")) {
		return
	}
	ctx, finish := beginTransfer(w, r)
	if finish == nil {
		return
	}
	defer finish()
	id, me := r.PathValue("id"), middleware.Current(r).UserID
	var key, status string
	var size int64
	var expected []byte
	var expired bool
	err := s.DB.QueryRow(ctx, `SELECT object_key,ciphertext_size,ciphertext_hash,status,
		created_at < now()-interval '5 minutes' FROM attachments
		WHERE id=$1 AND owner_user_id=$2 AND status IN ('pending','stored','verified')`, id, me).Scan(&key, &size, &expected, &status, &expired)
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
	h := sha256.New()
	var dst io.Writer = h
	var staged *stagedUpload
	if status == "pending" {
		staged, err = s.Storage.newUpload()
		if err != nil {
			middleware.Fail(w, r, 503, "object_storage_unavailable")
			return
		}
		defer staged.discard()
		dst = io.MultiWriter(staged, h)
	}
	n, err := io.Copy(dst, http.MaxBytesReader(w, r.Body, size))
	if err != nil {
		var storageErr *os.PathError
		if errors.As(err, &storageErr) {
			middleware.Fail(w, r, 503, "object_storage_unavailable")
		} else {
			middleware.Fail(w, r, 400, "size_mismatch")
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
	// A retry still authenticates the body, but never overwrites a live object.
	if staged == nil {
		w.WriteHeader(204)
		return
	}

	// Take the row lock only after the client finished streaming. Concurrent
	// deletes, retries and the reaper must serialize with object publication.
	err = pgx.BeginFunc(ctx, s.DB, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, "UPDATE attachments SET status='stored' WHERE id=$1 AND owner_user_id=$2 AND status='pending'", id, me)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			var current string
			return tx.QueryRow(ctx, "SELECT status FROM attachments WHERE id=$1 AND owner_user_id=$2 AND status IN ('stored','verified')", id, me).Scan(&current)
		}
		return s.Storage.publish(ctx, key, staged, size)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		middleware.Fail(w, r, 409, "upload_expired")
		return
	}
	if err != nil {
		// Never delete on an ambiguous commit. The pending row is retryable
		// and will be reconciled if the upload is abandoned.
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	w.WriteHeader(204)
}

func (s Service) Complete(w http.ResponseWriter, r *http.Request) {
	if !s.ready(w, r) {
		return
	}
	var in struct {
		AttachmentID string `json:"attachmentID"`
	}
	if !middleware.Decode(w, r, &in) {
		return
	}
	if !validID(w, r, in.AttachmentID) {
		return
	}
	ctx, finish := beginTransfer(w, r)
	if finish == nil {
		return
	}
	defer finish()
	var key string
	var size int64
	var expected []byte
	e := s.DB.QueryRow(ctx, "SELECT object_key,ciphertext_size,ciphertext_hash FROM attachments WHERE id=$1 AND owner_user_id=$2 AND status IN ('pending','stored','verified')", in.AttachmentID, middleware.Current(r).UserID).Scan(&key, &size, &expected)
	if !lookupOK(w, r, e) {
		return
	}
	obj, e := s.Storage.Open(ctx, key)
	if e != nil {
		middleware.Fail(w, r, 503, "object_storage_unavailable")
		return
	}
	defer obj.Close()
	h := sha256.New()
	n, e := io.Copy(h, io.LimitReader(obj, size+1))
	if e != nil {
		middleware.Fail(w, r, 503, "object_storage_unavailable")
		return
	}
	if n != size || !bytes.Equal(h.Sum(nil), expected) {
		middleware.Fail(w, r, 400, "ciphertext_mismatch")
		return
	}
	tag, e := s.DB.Exec(ctx, "UPDATE attachments SET status='verified' WHERE id=$1 AND owner_user_id=$2 AND status IN ('pending','stored','verified')", in.AttachmentID, middleware.Current(r).UserID)
	if e != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	if tag.RowsAffected() == 0 {
		middleware.Fail(w, r, 409, "upload_state_changed")
		return
	}
	w.WriteHeader(204)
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
	ctx, finish := beginTransfer(w, r)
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
		middleware.Fail(w, r, 503, "object_storage_unavailable")
		return
	}
	defer obj.Close()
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
	id := r.PathValue("id")
	me := middleware.Current(r).UserID
	var key string
	e := s.DB.QueryRow(r.Context(), "UPDATE attachments SET status='deleted' WHERE id=$1 AND owner_user_id=$2 RETURNING object_key", id, me).Scan(&key)
	if !lookupOK(w, r, e) {
		return
	}
	if e = s.Storage.Delete(r.Context(), key); e != nil {
		middleware.Fail(w, r, 503, "object_storage_unavailable")
		return
	}
	_, e = s.DB.Exec(r.Context(), "DELETE FROM attachments WHERE id=$1 AND owner_user_id=$2 AND status='deleted'", id, me)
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
	queryCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	rows, err := s.DB.Query(queryCtx, `WITH stale AS (
		SELECT id FROM attachments
		WHERE created_at <= $1::timestamptz
		AND ($2::timestamptz IS NULL OR (created_at, id) > ($2, $3::uuid))
		AND (status='deleted' OR (status IN ('pending','stored') AND created_at < $1-interval '10 minutes')
			OR (status='verified' AND message_id IS NULL AND created_at < $1-interval '24 hours'))
		ORDER BY created_at, id LIMIT $4 FOR UPDATE SKIP LOCKED
	), claimed AS (
		UPDATE attachments a SET status='deleted' FROM stale
		WHERE a.id=stale.id RETURNING a.id, a.object_key, a.created_at
	) SELECT id, object_key, created_at FROM claimed ORDER BY created_at, id`,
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
	queryCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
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
			deleteCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
			err := s.Storage.Delete(deleteCtx, i.key)
			cancel()
			if err != nil {
				cleanupErr = err
				continue
			}
			deleted = append(deleted, i.id)
		}
		if len(deleted) > 0 {
			queryCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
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
