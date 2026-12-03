package sqliteutil

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"strings"
)

// BeginImmediate, Commit and Rollback are the only way coordinator code opens
// and ends a hand-managed transaction on a reserved *sql.Conn. Together they
// guarantee that the connection never returns to the pool with a transaction
// open. With one writer connection per pool, a leaked transaction fails every
// later transaction until a restart, and direct writes land in it and are lost.
//
// The modernc.org/sqlite driver reports ctx.Err() for a statement whenever the
// context ends while it runs, even if SQLite completed the statement. So an
// error from BEGIN does not mean "no transaction", and an error from COMMIT
// does not mean "not committed".

// BeginImmediate takes the SQLite write lock on conn. On error no transaction
// is left open on conn, including one left there by an earlier user, so never
// call it on a conn that is already inside your own transaction.
func BeginImmediate(ctx context.Context, conn *sql.Conn) error {
	return begin(ctx, conn, `BEGIN IMMEDIATE`)
}

// BeginDeferred is BeginImmediate for a read-only snapshot: it takes no lock.
func BeginDeferred(ctx context.Context, conn *sql.Conn) error {
	return begin(ctx, conn, `BEGIN`)
}

func begin(ctx context.Context, conn *sql.Conn, stmt string) error {
	if _, err := conn.ExecContext(ctx, stmt); err != nil {
		Rollback(conn)
		return err
	}
	return nil
}

// Commit commits the transaction on conn. A ctx that already ended is refused
// before anything is committed. Past that check COMMIT ignores ctx, so its
// result is the real outcome. The caller must Rollback on error.
//
// COMMIT has no timeout of its own: the driver cannot stop a running COMMIT,
// so a deadline would only report a committed transaction as failed.
func Commit(ctx context.Context, conn *sql.Conn) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	_, err := conn.ExecContext(context.Background(), `COMMIT`)
	return err
}

// Rollback ends any transaction open on conn, whatever happened to the
// caller's context. If SQLite cannot end it, the connection is discarded and
// the pool opens a fresh one. Calling it with no transaction open is harmless.
func Rollback(conn *sql.Conn) {
	_, err := conn.ExecContext(context.Background(), `ROLLBACK`)
	// SQLite ends the transaction itself on some errors (for example an
	// interrupted write). That connection is clean and is kept: discarding it
	// would destroy an in-memory database.
	if err != nil && !strings.Contains(err.Error(), "no transaction is active") {
		discard(conn)
	}
}

// discard closes the driver connection instead of returning it to the pool.
func discard(conn *sql.Conn) {
	_ = conn.Raw(func(any) error { return driver.ErrBadConn })
}
