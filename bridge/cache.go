// SPDX-License-Identifier: MIT
package main

import (
	"errors"
	"os"
	"path/filepath"
)

// Run under the bridge's store lock, before opening messages.db. Keep an
// unlinked cache intact for the owner, outside the active database and media
// paths. A brand-new empty database without messages needs no backup.
func isolateUnlinkedCache(dir string) error {
	db := filepath.Join(dir, "messages.db")
	_, err := os.Lstat(db)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	empty := err != nil
	if !empty {
		s, err := OpenStore(db)
		if err != nil {
			return err
		}
		err = s.db.QueryRow("SELECT NOT EXISTS(SELECT 1 FROM chats) AND NOT EXISTS(SELECT 1 FROM messages)").Scan(&empty)
		closeErr := s.Close()
		if err != nil {
			return err
		}
		if closeErr != nil {
			return closeErr
		}
	}
	media := filepath.Join(dir, "media")
	if _, err := os.Lstat(media); empty && errors.Is(err, os.ErrNotExist) {
		return nil
	}
	backup, err := os.MkdirTemp(dir, "unlinked-")
	if err != nil {
		return err
	}
	for _, name := range []string{"media", "messages.db-wal", "messages.db-shm", "messages.db"} {
		if err := os.Rename(filepath.Join(dir, name), filepath.Join(backup, name)); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	return nil
}
