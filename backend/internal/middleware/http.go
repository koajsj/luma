package middleware

import (
	"context"
	"encoding/json"
	"errors"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/redis/go-redis/v9"
	"io"
	"net"
	"net/http"
	"net/netip"
	"time"
)

type Error struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	RequestID string `json:"requestID"`
}
type Identity struct {
	UserID, DeviceID string
}
type key int

const identityKey key = 1

func WithIdentity(ctx context.Context, i Identity) context.Context {
	return context.WithValue(ctx, identityKey, i)
}
func Current(r *http.Request) Identity { i, _ := r.Context().Value(identityKey).(Identity); return i }

// LockActiveDevice shares the account lock taken exclusively by device roster
// mutations. Use a fresh statement after waiting: the original HTTP check may
// predate revocation, especially when a request streamed a large body.
func LockActiveDevice(ctx context.Context, tx pgx.Tx, identity Identity) error {
	var n int
	if err := tx.QueryRow(ctx, "SELECT 1 FROM users WHERE id=$1 AND disabled_at IS NULL FOR SHARE", identity.UserID).Scan(&n); err != nil {
		return err
	}
	return tx.QueryRow(ctx, "SELECT 1 FROM devices WHERE id=$1 AND user_id=$2 AND revoked_at IS NULL", identity.DeviceID, identity.UserID).Scan(&n)
}

func JSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
func Fail(w http.ResponseWriter, r *http.Request, status int, code string) {
	JSON(w, status, Error{Code: code, Message: http.StatusText(status), RequestID: r.Header.Get("X-Request-ID")})
}
func Decode(w http.ResponseWriter, r *http.Request, v any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, 2<<20)
	d := json.NewDecoder(r.Body)
	d.DisallowUnknownFields()
	if e := d.Decode(v); e != nil {
		Fail(w, r, 400, "invalid_request")
		return false
	}
	var extra any
	if e := d.Decode(&extra); !errors.Is(e, io.EOF) {
		Fail(w, r, 400, "invalid_request")
		return false
	}
	return true
}

// ClientIP accepts a forwarded address only from the configured reverse proxy.
// The proxy must replace, rather than append to, the incoming X-Forwarded-For header.
func ClientIP(r *http.Request, trustedProxy netip.Addr) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return "unknown"
	}
	peer, err := netip.ParseAddr(host)
	if err != nil {
		return "unknown"
	}
	if trustedProxy.IsValid() && peer.Unmap() == trustedProxy.Unmap() {
		forwarded, err := netip.ParseAddr(r.Header.Get("X-Forwarded-For"))
		if err == nil && !forwarded.IsUnspecified() {
			return forwarded.Unmap().String()
		}
	}
	return peer.Unmap().String()
}

// Allocate and expire the counter together. Repair an old counter left without
// a TTL by an interrupted INCR/EXPIRE pair as well.
var rateCounter = redis.NewScript(`
local count = redis.call('INCR', KEYS[1])
if redis.call('PTTL', KEYS[1]) < 0 then
    redis.call('PEXPIRE', KEYS[1], ARGV[1])
end
return count
`)

func Limit(redis *redis.Client, prefix string, max int, window time.Duration, trustedProxy netip.Addr, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ip := ClientIP(r, trustedProxy)
		key := "rate:" + prefix + ":" + ip
		n, e := rateCounter.Run(r.Context(), redis, []string{key}, window.Milliseconds()).Int64()
		if e != nil {
			Fail(w, r, 503, "rate_limit_unavailable")
			return
		}
		if n > int64(max) {
			Fail(w, r, 429, "rate_limited")
			return
		}
		next.ServeHTTP(w, r)
	})
}
func RequestID(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := uuid.NewString()
		r.Header.Set("X-Request-ID", id)
		w.Header().Set("X-Request-ID", id)
		next.ServeHTTP(w, r)
	})
}
