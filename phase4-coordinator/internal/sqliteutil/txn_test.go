package sqliteutil

import (
	"context"
	"database/sql"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

func writeOne(ctx context.Context, conn *sql.Conn) error {
	_, err := conn.ExecContext(ctx, `INSERT INTO t (v) VALUES ('x')`)
	return err
}

// The next BeginImmediate clears a transaction that did leak onto the pooled
// connection.
func TestBeginImmediateClearsLeakedTransaction(t *testing.T) {
	db := openTestDB(t)
	if _, err := db.Exec(`BEGIN IMMEDIATE`); err != nil {
		t.Fatal(err)
	}
	if err := Transact(context.Background(), db, writeOne); err == nil {
		t.Fatal("BEGIN inside a leaked transaction succeeded")
	}
	if err := Transact(context.Background(), db, writeOne); err != nil {
		t.Fatalf("leaked transaction was not cleared: %v", err)
	}
	if n := rowCount(t, db); n != 1 {
		t.Fatalf("rows=%d want 1", n)
	}
}

func TestTransactContextEndedBeforeCommitRollsBack(t *testing.T) {
	db := openTestDB(t)
	ctx, cancel := context.WithCancel(context.Background())
	err := Transact(ctx, db, func(ctx context.Context, conn *sql.Conn) error {
		err := writeOne(ctx, conn)
		cancel()
		return err
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("err=%v want context.Canceled", err)
	}
	if n := rowCount(t, db); n != 0 {
		t.Fatalf("rows=%d want 0 after cancelled transaction", n)
	}
	if err := Transact(context.Background(), db, writeOne); err != nil {
		t.Fatalf("next write: %v", err)
	}
}

// The in-memory database lives in its only connection, so a surviving table
// proves the connection was kept.
func TestRollbackWithoutTransactionKeepsConnection(t *testing.T) {
	db := openTestDB(t)
	conn, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	Rollback(conn)
	_ = conn.Close()
	if n := rowCount(t, db); n != 0 {
		t.Fatalf("rows=%d want 0", n)
	}
}

func TestDiscardDropsConnectionWithOpenTransaction(t *testing.T) {
	db, err := sql.Open("sqlite", WithPragmas(filepath.Join(t.TempDir(), "discard.db")))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	db.SetMaxOpenConns(1)
	conn, err := db.Conn(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if err := BeginImmediate(context.Background(), conn); err != nil {
		t.Fatal(err)
	}
	discard(conn)
	_ = conn.Close()
	if err := Transact(context.Background(), db, func(context.Context, *sql.Conn) error { return nil }); err != nil {
		t.Fatalf("pool reused the discarded connection: %v", err)
	}
}

// Every hand-managed transaction in the coordinator goes through this package.
func TestNoRawTransactionStatements(t *testing.T) {
	raw := regexp.MustCompile("(?i)Exec(Context)?\\(\\s*([\\w.()]+,)?\\s*[`\"]\\s*(BEGIN|COMMIT|END|ROLLBACK|SAVEPOINT)\\b")
	for _, root := range []string{"../../internal", "../../cmd"} {
		err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
			if err != nil || d.IsDir() || !strings.HasSuffix(path, ".go") ||
				strings.HasSuffix(path, "_test.go") || strings.HasSuffix(path, "sqliteutil/txn.go") {
				return err
			}
			src, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			for _, m := range raw.FindAllIndex(src, -1) {
				line := 1 + strings.Count(string(src[:m[0]]), "\n")
				t.Errorf("%s:%d: use sqliteutil.BeginImmediate, Commit and Rollback", path, line)
			}
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
	}
}
