// SPDX-License-Identifier: MIT
package main

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestUnlinkedDeviceIsolated(t *testing.T) {
	dir := t.TempDir()
	s, err := OpenStore(filepath.Join(dir, "messages.db"))
	must(t, err)
	_, err = s.InsertMessage(Message{ChatJID: "old", ID: "one", Text: "private", TS: 1})
	must(t, err)
	must(t, s.Close())
	must(t, os.Mkdir(filepath.Join(dir, "media"), 0700))
	ctx := context.Background()
	wa, err := NewWA(ctx, dir, NewWriter(io.Discard))
	must(t, err)
	defer wa.Disconnect()
	if _, err := dispatch(ctx, wa, Request{Method: "chats.list"}); err == nil {
		t.Fatal("unlinked device could read chats")
	}
	found, err := wa.store.SearchMessages(ctx, "private")
	must(t, err)
	if len(found) > 0 {
		t.Fatal("previous account visible in new store")
	}
	old, err := filepath.Glob(filepath.Join(dir, "unlinked-*", "messages.db"))
	must(t, err)
	if len(old) != 1 {
		t.Fatal("expected an isolated copy of the old store")
	}
	stored, err := OpenStore(old[0])
	must(t, err)
	defer stored.Close()
	got, err := stored.GetMessage("old", "one")
	must(t, err)
	if got.Text != "private" {
		t.Fatal("previous account data lost")
	}
}
