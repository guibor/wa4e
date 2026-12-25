// SPDX-License-Identifier: MIT
package main

import (
	"context"
	"testing"
)

func TestSearchAndPageSameSecond(t *testing.T) {
	s := newTestStore(t)
	for _, m := range []Message{
		{ID: "a", ChatJID: "x", TS: 2, Text: "At 3"},
		{ID: "b", ChatJID: "x", TS: 2, Text: "50% OFF שלום"},
		{ID: "c", ChatJID: "x", TS: 2, Text: "See you"},
		{ID: "b", ChatJID: "y", TS: 4, Text: "50X Off"},
	} {
		_, err := s.InsertMessage(m)
		must(t, err)
	}
	for _, query := range []string{"% off", "שלום"} {
		hits, err := s.SearchMessages(context.Background(), query)
		must(t, err)
		if len(hits) != 1 || hits[0].ChatJID != "x" || hits[0].ID != "b" {
			t.Fatalf("wrong search results: %+v", hits)
		}
	}
	page, err := s.listPage("x", 1, 0, "", "b")
	must(t, err)
	if len(page) != 1 || page[0].ID != "b" {
		t.Fatalf("wrong search context: %+v", page)
	}
	page, err = s.listPage("x", 2, 0, "b", "")
	must(t, err)
	if len(page) != 1 || page[0].ID != "a" {
		t.Fatalf("lost a same-second message: %+v", page)
	}
}
