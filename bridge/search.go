// SPDX-License-Identifier: MIT
package main

import (
	"context"
	"errors"
	"strings"
	"time"
)

// SearchMessages looks across the local cache only.  Bound the response size,
// query time and excerpt length, even when a short query matches every chat.
func (s *Store) SearchMessages(ctx context.Context, query string) ([]Message, error) {
	query = strings.TrimSpace(query)
	if query == "" {
		return nil, errors.New("enter text to search for")
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, chat_jid, ts, sender_name, from_me,
		       substr(text, max(1, instr(lower(text), lower(?)) - 32), 160)
		FROM messages WHERE instr(lower(text), lower(?)) > 0
		ORDER BY ts DESC, rowid DESC LIMIT 100`, query, query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Message{}
	for rows.Next() {
		var m Message
		if err := rows.Scan(&m.ID, &m.ChatJID, &m.TS, &m.SenderName, &m.FromMe, &m.Text); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}
