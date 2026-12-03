package main

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/apache/iceberg-go"
	iceio "github.com/apache/iceberg-go/io"
	"github.com/apache/iceberg-go/table"
)

// s3Store serves bucket bkt holding keys, each one byte, and answers 403 to a
// request for a key or a list prefix not under scope, as a store does to the
// vended credentials Lakekeeper scopes to a table directory.
func s3Store(t *testing.T, scope string, keys ...string) string {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		prefix, delimiter := r.URL.Query().Get("prefix"), r.URL.Query().Get("delimiter")
		list := r.URL.Query().Has("list-type")
		if !list {
			prefix = strings.TrimPrefix(r.URL.Path, "/bkt/")
		}
		switch {
		case !strings.HasPrefix(prefix, scope):
			http.Error(w, "<Error><Code>AccessDenied</Code></Error>", http.StatusForbidden)
		case !list && !slices.Contains(keys, prefix):
			http.NotFound(w, r)
		case !list:
			http.ServeContent(w, r, prefix, time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC), strings.NewReader("x"))
		default:
			var b strings.Builder
			b.WriteString("<ListBucketResult><IsTruncated>false</IsTruncated>")
			dirs := map[string]bool{}
			for _, key := range keys {
				rest, ok := strings.CutPrefix(key, prefix)
				dir, _, nested := strings.Cut(rest, "/")
				switch {
				case !ok:
				case nested && delimiter == "/":
					if !dirs[dir] {
						dirs[dir] = true
						fmt.Fprintf(&b, "<CommonPrefixes><Prefix>%s%s/</Prefix></CommonPrefixes>", prefix, dir)
					}
				default:
					fmt.Fprintf(&b, "<Contents><Key>%s</Key><Size>1</Size><LastModified>2026-01-01T00:00:00Z</LastModified></Contents>", key)
				}
			}
			b.WriteString("</ListBucketResult>")
			_, _ = io.WriteString(w, b.String())
		}
	}))
	t.Cleanup(srv.Close)
	return srv.URL
}

// Orphan cleanup of a table on S3 whose store holds an object at the path of
// the data directory as well as objects under it, and refuses a list outside
// the table directory. The dry run reports the two objects no metadata
// references.
func TestDeleteOrphans_WalksAnS3TableDirectory(t *testing.T) {
	ctx := context.Background()
	c := &Config{}
	c.S3.Endpoint = strings.TrimPrefix(s3Store(t, "t/", "t/data", "t/data/a.parquet", "t/metadata/v1.metadata.json"), "http://")
	c.S3.AccessKey, c.S3.SecretKey, c.S3.URLStyle = "key", "secret", "path"
	props, err := c.storageProps()
	if err != nil {
		t.Fatal(err)
	}
	meta, err := table.NewMetadata(mergeSchema(), iceberg.UnpartitionedSpec, table.UnsortedSortOrder, "s3://bkt/t", nil)
	if err != nil {
		t.Fatal(err)
	}
	loc := "s3://bkt/t/metadata/v1.metadata.json"
	tbl := table.New(table.Identifier{"ns", "t"}, meta, loc, func(ctx context.Context) (iceio.IO, error) {
		return iceio.LoadFS(ctx, props, loc)
	}, nil)

	if n, err := deleteOrphans(ctx, tbl, 0, true); err != nil || n != 2 {
		t.Errorf("dry run found %d orphan files (%v), want t/data and t/data/a.parquet", n, err)
	}
}
