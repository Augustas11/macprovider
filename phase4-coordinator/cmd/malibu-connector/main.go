// Command malibu-connector serves one local model to a Malibu Trusted
// Pool from a machine that cannot run the macOS provider CLI. It keeps
// one outbound WebSocket session to the coordinator, runs each request on the
// loopback llama-server, TensorFold or vLLM, and signs the SPEC-015 §N.12 receipt.
package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/augstar/macprovider-coordinator/internal/config"
)

// releaseID is the compatibility_set_id (owner/repo:vX.Y.Z@commit) of the
// release this binary was built from. Release builds set it with -ldflags -X.
var releaseID string

type options struct {
	coordinator string
	providerID  string
	token       string
	model       string
	version     string
	releaseID   string
	receiptKey  ed25519.PrivateKey
	identityKey ed25519.PrivateKey
}

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}

func run() error {
	var o options
	flag.StringVar(&o.coordinator, "coordinator", "https://coordinator.malibu.tech", "coordinator provider base URL")
	flag.StringVar(&o.providerID, "provider-id", "", "provider id")
	flag.StringVar(&o.model, "model", "", "model name to offer, e.g. qwen2.5-7b-instruct-q4")
	tokenFile := flag.String("token-file", "", "file holding the provider token")
	stateDir := flag.String("state-dir", "", "directory for this provider's signing keys")
	modelPath := flag.String("model-path", "", "the GGUF file llama-server serves, or the model directory TensorFold or vLLM serves")
	engineURL := flag.String("engine", "http://127.0.0.1:8080", "the engine's loopback origin")
	slots := flag.Int("slots", 8, "vLLM only: how many requests to run at once")
	flag.StringVar(&o.releaseID, "release-id", releaseID, "compatibility_set_id of the release this binary was built from")
	flag.Parse()
	for name, value := range map[string]string{"provider-id": o.providerID, "model": o.model, "token-file": *tokenFile, "state-dir": *stateDir, "model-path": *modelPath} {
		if value == "" {
			return fmt.Errorf("-%s is required", name)
		}
	}
	var ok bool
	if o.version, ok = config.CompatibilitySetIDVersion(o.releaseID); !ok {
		return errors.New("-release-id must be owner/repo:vX.Y.Z@commit")
	}
	u, err := url.Parse(o.coordinator)
	if err != nil || u.Host == "" || (u.Scheme != "https" && !(u.Scheme == "http" && isLoopback(u))) {
		return errors.New("-coordinator must be an https URL")
	}
	o.coordinator = strings.TrimRight(o.coordinator, "/")
	token, err := os.ReadFile(*tokenFile)
	if err != nil {
		return err
	}
	o.token = strings.TrimSpace(string(token))
	if err := os.MkdirAll(*stateDir, 0o700); err != nil {
		return err
	}
	if o.receiptKey, err = loadOrCreateKey(filepath.Join(*stateDir, "receipt.key")); err != nil {
		return err
	}
	if o.identityKey, err = loadOrCreateKey(filepath.Join(*stateDir, "identity.key")); err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	// A second signal ends the process at once.
	context.AfterFunc(ctx, stop)
	log.Printf("hashing %s", *modelPath)
	rt, err := newEngine(ctx, *engineURL, *modelPath, *slots)
	if err != nil {
		return err
	}
	log.Printf("engine ready: sha256=%s context=%d slots=%d tps=%.1f", rt.hash, rt.capacity().contextTokens, rt.capacity().slots, rt.capacity().tps)
	return serve(ctx, o, rt)
}

// serve reconnects until ctx ends. The model offer follows the first accepted
// session, because that session enrolls the identity key it signs with.
func serve(ctx context.Context, o options, rt *engine) error {
	var offer sync.Once
	for backoff := time.Second; ; backoff = min(2*backoff, 30*time.Second) {
		s, err := connect(ctx, o, rt)
		if err == nil {
			backoff = time.Second
			log.Printf("connected as %s", o.providerID)
			offer.Do(func() {
				go func() {
					for err := submitOffer(ctx, o, rt); err != nil && ctx.Err() == nil; err = submitOffer(ctx, o, rt) {
						log.Printf("model offer: %v", err)
						select {
						case <-ctx.Done():
						case <-time.After(30 * time.Second):
						}
					}
				}()
			})
			err = s.run(ctx)
		}
		if ctx.Err() != nil {
			return nil
		}
		log.Printf("session ended: %v; reconnecting in %s", err, backoff)
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(backoff):
		}
	}
}

func isLoopback(u *url.URL) bool {
	ip := net.ParseIP(u.Hostname())
	return ip != nil && ip.IsLoopback()
}

func loadOrCreateKey(path string) (ed25519.PrivateKey, error) {
	raw, err := os.ReadFile(path)
	if err == nil {
		seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(raw)))
		if err != nil || len(seed) != ed25519.SeedSize {
			return nil, fmt.Errorf("%s is not a signing key", path)
		}
		return ed25519.NewKeyFromSeed(seed), nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	// O_EXCL: two connectors must never end up with different keys in one place.
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return nil, err
	}
	if _, err := f.WriteString(base64.StdEncoding.EncodeToString(key.Seed()) + "\n"); err != nil {
		f.Close()
		return nil, err
	}
	return key, f.Close()
}
