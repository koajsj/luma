package config

import (
	"errors"
	"net/netip"
	"os"
	"strconv"
)

type Config struct {
	Addr, DatabaseURL, RedisURL                    string
	MigrationsDir, LocalStorageDir                 string
	S3Endpoint, S3Bucket, S3AccessKey, S3SecretKey string
	TLSCert, TLSKey                                string
	UserIDHMACSecret                               string
	TrustedProxyIP                                 netip.Addr
	AutoMigrate, S3Secure, AllowInsecureLocal      bool
}

func get(k, fallback string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return fallback
}

func LoadMigration() (Config, error) {
	c := Config{
		DatabaseURL:      os.Getenv("DATABASE_URL"),
		MigrationsDir:    get("MIGRATIONS_DIR", "migrations"),
		UserIDHMACSecret: os.Getenv("LUMA_USERID_HMAC_SECRET"),
	}
	if c.DatabaseURL == "" {
		return c, errors.New("DATABASE_URL required")
	}
	return c, nil
}

func Load() (Config, error) {
	c, err := LoadMigration()
	if err != nil {
		return c, err
	}

	c.Addr = get("LUMA_ADDR", ":8080")
	c.RedisURL = get("REDIS_URL", "redis://localhost:6379/0")
	c.LocalStorageDir = os.Getenv("LOCAL_STORAGE_DIR")
	c.S3Endpoint = os.Getenv("S3_ENDPOINT")
	c.S3Bucket = get("S3_BUCKET", "luma-ciphertext")
	c.S3AccessKey = os.Getenv("S3_ACCESS_KEY")
	c.S3SecretKey = os.Getenv("S3_SECRET_KEY")
	c.TLSCert = os.Getenv("TLS_CERT_FILE")
	c.TLSKey = os.Getenv("TLS_KEY_FILE")
	c.AutoMigrate, err = strconv.ParseBool(get("LUMA_AUTO_MIGRATE", "true"))
	if err != nil {
		return c, errors.New("invalid LUMA_AUTO_MIGRATE; use true or false")
	}
	if raw := os.Getenv("LUMA_TRUSTED_PROXY_IP"); raw != "" {
		c.TrustedProxyIP, err = netip.ParseAddr(raw)
		if err != nil || c.TrustedProxyIP.IsUnspecified() {
			return c, errors.New("invalid LUMA_TRUSTED_PROXY_IP")
		}
	}
	c.S3Secure, err = strconv.ParseBool(get("S3_SECURE", "true"))
	if err != nil {
		return c, errors.New("invalid S3_SECURE; use true or false")
	}
	c.AllowInsecureLocal, err = strconv.ParseBool(get("LUMA_ALLOW_INSECURE_LOCAL", "false"))
	if err != nil {
		return c, errors.New("invalid LUMA_ALLOW_INSECURE_LOCAL; use true or false")
	}
	if (c.TLSCert == "") != (c.TLSKey == "") {
		return c, errors.New("TLS cert and key must both be set")
	}
	if c.TLSCert == "" && !c.AllowInsecureLocal {
		return c, errors.New("TLS required; allow HTTP only on a trusted private listener")
	}
	return c, nil
}
