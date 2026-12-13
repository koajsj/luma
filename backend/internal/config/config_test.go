package config

import "testing"

func TestS3SecureConfiguration(t *testing.T) {
	t.Setenv("DATABASE_URL", "postgres://example.invalid/luma")
	t.Setenv("TLS_CERT_FILE", "")
	t.Setenv("TLS_KEY_FILE", "")
	t.Setenv("LUMA_ALLOW_INSECURE_LOCAL", "true")
	t.Setenv("LUMA_AUTO_MIGRATE", "true")
	t.Setenv("LUMA_TRUSTED_PROXY_IP", "")
	for _, tt := range []struct {
		value   string
		secure  bool
		wantErr bool
	}{
		{value: "", secure: true},
		{value: "false"},
		{value: "tru", wantErr: true},
	} {
		t.Setenv("S3_SECURE", tt.value)
		cfg, err := Load()
		if (err != nil) != tt.wantErr || err == nil && cfg.S3Secure != tt.secure {
			t.Errorf("S3_SECURE=%q: secure=%v, error=%v", tt.value, cfg.S3Secure, err)
		}
	}
}
