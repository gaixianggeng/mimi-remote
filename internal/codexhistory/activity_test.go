package codexhistory

import (
	"context"
	"database/sql"
	"path/filepath"
	"testing"
)

func TestRecentActivityUsesLatestUnarchivedTimeAndSupportsSeconds(t *testing.T) {
	for _, tc := range []struct {
		field string
		scale int64
	}{{"updated_at_ms", 1000}, {"updated_at", 1}} {
		t.Run(tc.field, func(t *testing.T) {
			home := t.TempDir()
			db, err := sql.Open("sqlite", filepath.Join(home, "state_5.sqlite"))
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			if _, err := db.Exec("CREATE TABLE threads(cwd TEXT, " + tc.field + " INTEGER, archived INTEGER)"); err != nil {
				t.Fatal(err)
			}
			if _, err := db.Exec("INSERT INTO threads VALUES('repo',?,0),('repo',?,0),('repo',?,1),('other',?,1)",
				10*tc.scale, 20*tc.scale, 30*tc.scale, 40*tc.scale); err != nil {
				t.Fatal(err)
			}
			activity := RecentActivity(t.Context(), home)
			if len(activity) != 1 || activity["repo"].Unix() != 20 {
				t.Fatalf("unexpected recent activity: %v", activity)
			}
			ctx, cancel := context.WithCancel(t.Context())
			cancel()
			if len(RecentActivity(ctx, home)) != 0 {
				t.Fatal("unexpected rows after cancellation")
			}
		})
	}
}
