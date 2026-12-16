package file

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/minio/minio-go/v7"
)

// Storage contains opaque ciphertext bytes only. Authorization stays in Service.
type Storage interface {
	Check(context.Context) error
	newUpload() (*stagedUpload, error)
	publish(context.Context, string, *stagedUpload, int64) error
	syncPublished() error
	Open(context.Context, string) (*storedObject, error)
	Delete(context.Context, string) error
}

var errObjectDamaged = errors.New("stored ciphertext does not match attachment metadata")

type storedObject struct {
	io.ReadCloser
	size int64
}

type stagedUpload struct {
	*os.File
	path string // nonempty only while a local temporary name still exists
}

func (u *stagedUpload) discard() {
	if u.File != nil {
		_ = u.Close()
	}
	if u.path != "" {
		_ = os.Remove(u.path)
	}
}

type S3Storage struct {
	Client *minio.Client
	Bucket string
}

// A private, seekable file lets us authenticate the full upload before
// publishing anything, without holding an attachment-sized heap buffer.
func (s S3Storage) newUpload() (*stagedUpload, error) {
	f, err := os.CreateTemp("", ".luma-upload-*")
	if err != nil {
		return nil, err
	}
	// The S3 client only needs the descriptor. Unlink even if the process dies.
	if err = os.Remove(f.Name()); err != nil {
		_ = f.Close()
		return nil, err
	}
	return &stagedUpload{File: f}, nil
}

func (s S3Storage) publish(ctx context.Context, key string, f *stagedUpload, size int64) error {
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return err
	}
	_, err := s.Client.PutObject(ctx, s.Bucket, key, f.File, size,
		minio.PutObjectOptions{ContentType: "application/octet-stream", DisableMultipart: true})
	return err
}

// The object service owns durability once a PUT succeeds.
func (s S3Storage) syncPublished() error { return nil }

func (s S3Storage) Open(ctx context.Context, key string) (*storedObject, error) {
	// Use the same response for the length and stream so they refer to one object version.
	object, info, _, err := (minio.Core{Client: s.Client}).GetObject(ctx, s.Bucket, key, minio.GetObjectOptions{})
	if err != nil {
		if minio.ToErrorResponse(err).Code == minio.NoSuchKey {
			return nil, os.ErrNotExist
		}
		return nil, err
	}
	return &storedObject{ReadCloser: object, size: info.Size}, nil
}
func (s S3Storage) Delete(ctx context.Context, key string) error {
	return s.Client.RemoveObject(ctx, s.Bucket, key, minio.RemoveObjectOptions{})
}
func (s S3Storage) Check(ctx context.Context) error {
	ok, err := s.Client.BucketExists(ctx, s.Bucket)
	if err != nil {
		return err
	}
	if !ok {
		return errors.New("object storage unavailable")
	}
	return nil
}

type LocalStorage struct{ Root string }

func (s LocalStorage) Check(ctx context.Context) error {
	// A writable staging directory alone doesn't guarantee that uploads
	// can be renamed into the ciphertext directory (permissions or EXDEV).
	f, err := s.newUpload()
	if err != nil {
		return err
	}
	defer f.discard()
	if err := ctx.Err(); err != nil {
		return err
	}
	probe, err := os.CreateTemp(filepath.Dir(s.stagingDir()), ".upload-ready-*")
	if err != nil {
		return err
	}
	if err := probe.Close(); err != nil {
		_ = os.Remove(probe.Name())
		return err
	}
	return errors.Join(s.publishToPath(ctx, probe.Name(), f), removeDurably(probe.Name()))
}

func NewLocalStorage(root string) (LocalStorage, error) {
	if !filepath.IsAbs(root) {
		return LocalStorage{}, errors.New("LOCAL_STORAGE_DIR must be absolute")
	}
	root = filepath.Clean(root)
	local := LocalStorage{Root: root}
	for _, dir := range []string{filepath.Join(root, "ciphertext"), local.stagingDir()} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			return LocalStorage{}, err
		}
		info, err := os.Lstat(dir)
		if err != nil || !info.IsDir() {
			return LocalStorage{}, errors.New("invalid ciphertext storage directory")
		}
		if err := os.Chmod(dir, 0700); err != nil {
			return LocalStorage{}, err
		}
	}
	// Persist the ciphertext directory's entry within the configured volume.
	if err := syncDirectory(root); err != nil {
		return LocalStorage{}, err
	}
	return local, nil
}

func (s LocalStorage) path(key string) (string, error) {
	parts := strings.Split(key, "/")
	if len(parts) != 2 || parts[0] != "ciphertext" {
		return "", errors.New("invalid object key")
	}
	id, err := uuid.Parse(parts[1])
	if err != nil || id.String() != parts[1] {
		return "", errors.New("invalid object key")
	}
	return filepath.Join(s.Root, "ciphertext", id.String()), nil
}

// Keep staging on the same filesystem as the atomic rename destination,
// outside the object namespace and covered by the backup's .upload-* exclusion.
func (s LocalStorage) stagingDir() string {
	return filepath.Join(s.Root, "ciphertext", ".upload-staging")
}

func (s LocalStorage) discardAbandonedUploads(ctx context.Context) error {
	d, err := os.Open(s.stagingDir())
	if err != nil {
		return err
	}
	defer d.Close()
	// Uploads time out after five minutes. Only remove our own abandoned
	// ciphertext files, never a committed object or an unrelated directory.
	cutoff := time.Now().Add(-15 * time.Minute)
	removed := false
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		entries, err := d.ReadDir(128)
		if errors.Is(err, io.EOF) {
			if removed {
				return d.Sync()
			}
			return nil
		}
		if err != nil {
			return err
		}
		for _, ent := range entries {
			if !strings.HasPrefix(ent.Name(), ".upload-") {
				continue
			}
			info, err := ent.Info()
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			if err != nil {
				return err
			}
			if info.Mode().IsRegular() && info.ModTime().Before(cutoff) {
				if err := os.Remove(filepath.Join(d.Name(), ent.Name())); err != nil && !errors.Is(err, os.ErrNotExist) {
					return err
				}
				removed = true
			}
		}
	}
}

func (s LocalStorage) newUpload() (*stagedUpload, error) {
	f, err := os.CreateTemp(s.stagingDir(), ".upload-*")
	if err != nil {
		return nil, err
	}
	return &stagedUpload{File: f, path: f.Name()}, nil
}

func (s LocalStorage) publish(ctx context.Context, key string, f *stagedUpload, _ int64) error {
	path, err := s.path(key)
	if err != nil {
		return err
	}
	return s.publishToPath(ctx, path, f)
}

func (s LocalStorage) publishToPath(ctx context.Context, path string, f *stagedUpload) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	err := f.Close()
	f.File = nil
	if err != nil {
		return err
	}
	if err = ctx.Err(); err != nil {
		return err
	}
	if err = os.Rename(f.path, path); err != nil {
		return err
	}
	f.path = ""
	return s.syncPublished()
}

func (s LocalStorage) syncPublished() error {
	// Persist the new name before the removal of the staging name.
	if err := syncDirectory(filepath.Dir(s.stagingDir())); err != nil {
		return err
	}
	return syncDirectory(s.stagingDir())
}

func syncDirectory(path string) error {
	dir, err := os.Open(path)
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Sync()
}

func (s LocalStorage) Put(ctx context.Context, key string, data []byte) error {
	f, err := s.newUpload()
	if err != nil {
		return err
	}
	defer f.discard()
	if _, err := f.Write(data); err != nil {
		return err
	}
	return s.publish(ctx, key, f, int64(len(data)))
}

func (s LocalStorage) Open(ctx context.Context, key string) (*storedObject, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	path, err := s.path(key)
	if err != nil {
		return nil, err
	}
	info, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errObjectDamaged
	}
	obj, err := os.OpenInRoot(filepath.Dir(path), filepath.Base(path))
	if err != nil {
		return nil, err
	}
	info, err = obj.Stat()
	if err != nil {
		_ = obj.Close()
		return nil, err
	}
	return &storedObject{ReadCloser: obj, size: info.Size()}, nil
}
func (s LocalStorage) Delete(ctx context.Context, key string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	path, err := s.path(key)
	if err != nil {
		return err
	}
	return removeDurably(path)
}

func removeDurably(path string) error {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	// A previous delete may have removed the name but failed to sync it.
	return syncDirectory(filepath.Dir(path))
}
