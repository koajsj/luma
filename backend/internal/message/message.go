package message

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net/http"
	"sort"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"luma/backend/internal/file"
	"luma/backend/internal/friend"
	"luma/backend/internal/middleware"
	"luma/backend/internal/sync"
)

type Service struct {
	DB     *pgxpool.Pool
	Notify sync.Notifier
	Files  file.Service
}
type Envelope struct {
	RecipientDeviceID string `json:"recipientDeviceID"`
	Ciphertext        string `json:"ciphertext"`
	KeyVersion        int    `json:"keyVersion"`
	MessageKeyIndex   int64  `json:"messageKeyIndex"`
}
type SendRequest struct {
	MessageID          string     `json:"messageID"`
	ConversationID     string     `json:"conversationID"`
	EncryptionVersion  int        `json:"encryptionVersion"`
	RecipientEnvelopes []Envelope `json:"recipientEnvelopes"`
	AttachmentIDs      []string   `json:"attachmentIDs"`
}

func decodeEnvelopes(v []Envelope) (map[string][]byte, bool) {
	out := map[string][]byte{}
	for _, x := range v {
		if _, e := uuid.Parse(x.RecipientDeviceID); e != nil || x.KeyVersion < 1 || x.MessageKeyIndex < 0 {
			return nil, false
		}
		b, e := base64.RawURLEncoding.DecodeString(x.Ciphertext)
		if e != nil || len(b) < 28 || len(b) > 1<<20 {
			return nil, false
		}
		if _, found := out[x.RecipientDeviceID]; found {
			return nil, false
		}
		out[x.RecipientDeviceID] = b
	}
	return out, len(out) > 0
}
func authorizeWrite(w http.ResponseWriter, r *http.Request, tx pgx.Tx) bool {
	err := middleware.LockActiveDevice(r.Context(), tx, middleware.Current(r))
	if err == pgx.ErrNoRows {
		middleware.Fail(w, r, 403, "forbidden")
		return false
	}
	if err != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return false
	}
	return true
}

func (s Service) allowed(tx pgx.Tx, r *http.Request, cid string) (map[string]bool, bool) {
	i := middleware.Current(r)
	var other string
	e := tx.QueryRow(r.Context(), "SELECT m2.user_id FROM conversation_members m1 JOIN conversation_members m2 ON m1.conversation_id=m2.conversation_id AND m2.user_id<>m1.user_id WHERE m1.conversation_id=$1 AND m1.user_id=$2", cid, i.UserID).Scan(&other)
	if e != nil {
		return nil, false
	}
	if friend.LockPair(r, tx, i.UserID, other) != nil {
		return nil, false
	}
	var friends bool
	e = tx.QueryRow(r.Context(), "SELECT EXISTS(SELECT 1 FROM friendships WHERE user_a=LEAST($1::uuid,$2::uuid) AND user_b=GREATEST($1::uuid,$2::uuid)) AND NOT EXISTS(SELECT 1 FROM blocks WHERE (blocker=$1 AND blocked=$2) OR (blocker=$2 AND blocked=$1))", i.UserID, other).Scan(&friends)
	if e != nil || !friends {
		return nil, false
	}
	rows, e := tx.Query(r.Context(), "SELECT d.id FROM devices d JOIN conversation_members m ON m.user_id=d.user_id WHERE m.conversation_id=$1 AND d.revoked_at IS NULL AND d.id<>$2", cid, i.DeviceID)
	if e != nil {
		return nil, false
	}
	defer rows.Close()
	out := map[string]bool{}
	for rows.Next() {
		var id string
		if rows.Scan(&id) != nil {
			return nil, false
		}
		out[id] = true
	}
	return out, rows.Err() == nil
}
func equalDevices(expected map[string]bool, actual map[string][]byte) bool {
	if len(expected) != len(actual) {
		return false
	}
	for id := range expected {
		if _, ok := actual[id]; !ok {
			return false
		}
	}
	return true
}
func hashRequest(in SendRequest) []byte {
	sort.Slice(in.RecipientEnvelopes, func(i, j int) bool {
		return in.RecipientEnvelopes[i].RecipientDeviceID < in.RecipientEnvelopes[j].RecipientDeviceID
	})
	sort.Strings(in.AttachmentIDs)
	b, _ := json.Marshal(in)
	h := sha256.Sum256(b)
	return h[:]
}
func readSendRequest(w http.ResponseWriter, r *http.Request) (SendRequest, bool) {
	var in SendRequest
	if !middleware.Decode(w, r, &in) {
		return in, false
	}
	messageID, e := uuid.Parse(in.MessageID)
	if e != nil {
		middleware.Fail(w, r, 400, "invalid_message_id")
		return in, false
	}
	conversationID, e := uuid.Parse(in.ConversationID)
	if e != nil || in.EncryptionVersion != 4 || len(in.RecipientEnvelopes) > 32 || len(in.AttachmentIDs) > 32 {
		middleware.Fail(w, r, 400, "invalid_request")
		return in, false
	}
	in.MessageID, in.ConversationID = messageID.String(), conversationID.String()
	return in, true
}

func readIdempotencyKey(w http.ResponseWriter, r *http.Request) string {
	key := r.Header.Get("Idempotency-Key")
	if len(key) < 8 || len(key) > 128 {
		middleware.Fail(w, r, 400, "idempotency_required")
		return ""
	}
	return key
}

// Acceptance reads only the original v4 attachment commit. A miss cannot
// authorize a resend, and deleted messages can still attest to their commit.
func (s Service) Acceptance(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	in, ok := readSendRequest(w, r)
	if !ok {
		return
	}
	if len(in.AttachmentIDs) == 0 {
		middleware.Fail(w, r, 400, "invalid_request")
		return
	}
	idem := readIdempotencyKey(w, r)
	if idem == "" {
		return
	}
	i := middleware.Current(r)
	var accepted bool
	err := s.DB.QueryRow(r.Context(), `
		SELECT EXISTS (
			SELECT 1 FROM messages m
			JOIN devices d ON d.id=m.sender_device_id AND d.user_id=m.sender_user_id
			JOIN users u ON u.id=m.sender_user_id
			WHERE m.id=$1 AND m.conversation_id=$2 AND m.sender_user_id=$3 AND m.sender_device_id=$4
			  AND m.idempotency_key=$5 AND m.request_hash=$6 AND m.encryption_version=4
			  AND d.revoked_at IS NULL AND u.disabled_at IS NULL
		)`, in.MessageID, in.ConversationID, i.UserID, i.DeviceID, idem, hashRequest(in)).Scan(&accepted)
	if err != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	if !accepted {
		middleware.Fail(w, r, 404, "not_found")
		return
	}
	middleware.JSON(w, 200, map[string]string{"messageID": in.MessageID, "status": "already_stored"})
}

func (s Service) Send(w http.ResponseWriter, r *http.Request) {
	in, ok := readSendRequest(w, r)
	if !ok {
		return
	}
	actual, ok := decodeEnvelopes(in.RecipientEnvelopes)
	if !ok {
		middleware.Fail(w, r, 400, "invalid_envelopes")
		return
	}
	idem := readIdempotencyKey(w, r)
	if idem == "" {
		return
	}
	hash := hashRequest(in)
	i := middleware.Current(r)
	tx, e := s.DB.BeginTx(r.Context(), pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if e != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	defer tx.Rollback(r.Context())
	// Lock both uniqueness domains before any row locks, in a stable order.
	// The message ID is global; the idempotency key is scoped to the sender device.
	messageLock := sha256.Sum256([]byte("message-id:" + in.MessageID))
	idemLock := sha256.Sum256([]byte("message-idempotency:" + i.DeviceID + ":" + idem))
	lockKeys := []int64{int64(binary.BigEndian.Uint64(messageLock[:8])), int64(binary.BigEndian.Uint64(idemLock[:8]))}
	sort.Slice(lockKeys, func(a, b int) bool { return lockKeys[a] < lockKeys[b] })
	for _, key := range lockKeys {
		if _, e = tx.Exec(r.Context(), "SELECT pg_advisory_xact_lock($1)", key); e != nil {
			middleware.Fail(w, r, 503, "storage_unavailable")
			return
		}
	}
	if !authorizeWrite(w, r, tx) {
		return
	}
	rows, e := tx.Query(r.Context(), "SELECT id,request_hash,idempotency_key FROM messages WHERE sender_device_id=$2 AND (id=$1 OR idempotency_key=$3)", in.MessageID, i.DeviceID, idem)
	if e != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	found, conflict := false, false
	for rows.Next() {
		var oldID, oldKey string
		var oldHash []byte
		if e = rows.Scan(&oldID, &oldHash, &oldKey); e != nil {
			break
		}
		found = true
		if oldID != in.MessageID || oldKey != idem || !bytes.Equal(oldHash, hash) {
			conflict = true
		}
	}
	if e == nil {
		e = rows.Err()
	}
	rows.Close()
	if e != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	if conflict {
		middleware.Fail(w, r, 409, "idempotency_conflict")
		return
	}
	if found {
		middleware.JSON(w, 200, map[string]string{"messageID": in.MessageID, "status": "already_stored"})
		return
	}
	expected, ok := s.allowed(tx, r, in.ConversationID)
	if !ok {
		middleware.Fail(w, r, 403, "forbidden")
		return
	}
	if !equalDevices(expected, actual) {
		middleware.Fail(w, r, 400, "recipient_device_mismatch")
		return
	}
	if len(in.AttachmentIDs) > 0 {
		// Keep the historical request digest (including Swift UUID casing),
		// but lock each attachment exactly once in canonical UUID order.
		for n, raw := range in.AttachmentIDs {
			id, err := uuid.Parse(raw)
			if err != nil {
				middleware.Fail(w, r, 400, "invalid_attachment")
				return
			}
			in.AttachmentIDs[n] = id.String()
		}
		sort.Strings(in.AttachmentIDs)
		for n := 1; n < len(in.AttachmentIDs); n++ {
			if in.AttachmentIDs[n] == in.AttachmentIDs[n-1] {
				middleware.Fail(w, r, 400, "invalid_attachment")
				return
			}
		}
		if !s.Files.CheckForSend(w, r, tx, in.AttachmentIDs) {
			return
		}
	}
	_, e = tx.Exec(r.Context(), "INSERT INTO messages(id,conversation_id,sender_user_id,sender_device_id,encryption_version,request_hash,idempotency_key) VALUES($1,$2,$3,$4,$5,$6,$7)", in.MessageID, in.ConversationID, i.UserID, i.DeviceID, in.EncryptionVersion, hash, idem)
	if e != nil {
		var pgErr *pgconn.PgError
		if errors.As(e, &pgErr) && pgErr.Code == "23505" {
			middleware.Fail(w, r, 409, "message_conflict")
		} else {
			middleware.Fail(w, r, 503, "storage_unavailable")
		}
		return
	}
	seqs := map[string]int64{}
	for _, env := range in.RecipientEnvelopes {
		b := actual[env.RecipientDeviceID]
		_, e = tx.Exec(r.Context(), "INSERT INTO message_envelopes(message_id,recipient_device_id,ciphertext,key_version,message_key_index) VALUES($1,$2,$3,$4,$5)", in.MessageID, env.RecipientDeviceID, b, env.KeyVersion, env.MessageKeyIndex)
		if e != nil {
			break
		}
		seqs[env.RecipientDeviceID], e = sync.Append(r.Context(), tx, env.RecipientDeviceID, "message.created", b, map[string]any{"messageID": in.MessageID, "conversationID": in.ConversationID, "senderUserID": i.UserID, "senderDeviceID": i.DeviceID, "encryptionVersion": in.EncryptionVersion, "keyVersion": env.KeyVersion, "messageKeyIndex": env.MessageKeyIndex})
		if e != nil {
			break
		}
	}
	if e == nil {
		for _, id := range in.AttachmentIDs {
			tag, updateErr := tx.Exec(r.Context(), "UPDATE attachments SET message_id=$1 WHERE id=$2 AND owner_user_id=$3 AND status IN ('complete','verified') AND message_id IS NULL", in.MessageID, id, i.UserID)
			e = updateErr
			if e != nil {
				break
			}
			if tag.RowsAffected() != 1 {
				middleware.Fail(w, r, 400, "invalid_attachment")
				return
			}
		}
	}
	if e != nil || tx.Commit(r.Context()) != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	for did, seq := range seqs {
		s.Notify.Notify(did, seq)
	}
	middleware.JSON(w, 201, map[string]string{"messageID": in.MessageID, "status": "stored"})
}

// Delivered is a server-authenticated transport hint. Read receipts and all
// user-visible mutations use per-device v4 encrypted events instead.
func (s Service) Delivered(w http.ResponseWriter, r *http.Request) {
	var in struct {
		MessageID string `json:"messageID"`
	}
	if !middleware.Decode(w, r, &in) {
		return
	}
	i := middleware.Current(r)
	tx, err := s.DB.BeginTx(r.Context(), pgx.TxOptions{IsoLevel: pgx.ReadCommitted})
	if err != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	defer tx.Rollback(r.Context())
	if !authorizeWrite(w, r, tx) {
		return
	}
	messageID, err := uuid.Parse(in.MessageID)
	if err != nil {
		middleware.Fail(w, r, 400, "invalid_message_id")
		return
	}
	in.MessageID = messageID.String()
	var senderUser, senderDevice string
	var version int
	err = tx.QueryRow(r.Context(), "SELECT m.sender_user_id,m.sender_device_id,m.encryption_version FROM message_envelopes env JOIN messages m ON m.id=env.message_id WHERE env.message_id=$1 AND env.recipient_device_id=$2", in.MessageID, i.DeviceID).Scan(&senderUser, &senderDevice, &version)
	if err == pgx.ErrNoRows || (err == nil && (version != 4 || senderUser == i.UserID)) {
		middleware.Fail(w, r, 403, "forbidden")
		return
	}
	if err != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	tag, err := tx.Exec(r.Context(), "INSERT INTO message_receipts(message_id,recipient_device_id,delivered_at) VALUES($1,$2,now()) ON CONFLICT(message_id,recipient_device_id) DO UPDATE SET delivered_at=now() WHERE message_receipts.delivered_at IS NULL", in.MessageID, i.DeviceID)
	if err != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	if tag.RowsAffected() == 0 {
		w.WriteHeader(204)
		return
	}
	// Append atomically checks and locks the original sender device. A revoked
	// device receives no event; do not redirect the receipt to another device.
	seq, err := sync.Append(r.Context(), tx, senderDevice, "message.delivered", nil, map[string]any{"messageID": in.MessageID, "recipientDeviceID": i.DeviceID, "senderUserID": i.UserID, "senderDeviceID": i.DeviceID})
	if err == pgx.ErrNoRows {
		err = nil
	} else if err != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	if err = tx.Commit(r.Context()); err != nil {
		middleware.Fail(w, r, 503, "storage_unavailable")
		return
	}
	if seq != 0 {
		s.Notify.Notify(senderDevice, seq)
	}
	w.WriteHeader(204)
}
