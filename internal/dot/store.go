// Package dot connects a single-owner Mimi host to a private Dot subscription.
// Messages and subscription credentials live only for this process.
package dot

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
)

const (
	historyLimit   = 100
	referenceLimit = 256
	retryLimit     = 4096
	queueLimit     = 16
	maxUpdates     = 32
)

var (
	errInvalid     = errors.New("invalid_message")
	errStale       = errors.New("conversation_changed")
	errUnavailable = errors.New("subscription_unavailable")
	errConflict    = errors.New("message_conflict")
	errBusy        = errors.New("too_many_messages")
)

type Message struct {
	ID        string `json:"id"`
	Role      string `json:"role"`
	Text      string `json:"text"`
	CreatedAt string `json:"createdAt"`
	Status    string `json:"status"`
	InReplyTo string `json:"inReplyTo,omitempty"`
}

type Snapshot struct {
	State          string    `json:"state"`
	ConversationID string    `json:"conversationId"`
	Messages       []Message `json:"messages"`
}

type Status struct {
	Enabled        bool   `json:"enabled"`
	ConversationID string `json:"conversationId,omitempty"`
	LatestReplyID  string `json:"latestReplyId,omitempty"`
}

type delivery struct{ subID, ref string }

type entry struct {
	message *Message
	updates map[string][sha256.Size]byte
}

// Only the owner-facing API knows client IDs. Only the tunnel sees opaque refs.
// No tool receives a destination, host token or conversation selector.
type Store struct {
	mu                    sync.Mutex
	conversationID, subID string
	expires               time.Time
	now                   func() time.Time
	messages              []*Message
	refs                  map[string]*entry
	// Bound reply references independently from displayed history. A delayed
	// result can arrive after the corresponding prompt has left the screen.
	recentRefs []string
	recentIDs  []string
	clients    map[string]*entry
	queue      chan delivery
}

func NewStore() *Store {
	return &Store{now: time.Now, conversationID: uuid.NewString(), queue: make(chan delivery, queueLimit)}
}

func (s *Store) Subscribe(subID string, expires time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if subID == "" {
		return
	}
	if s.subID != subID || !s.now().Before(s.expires) {
		// Reconnecting a different subscriber must not inherit the old chat.
		s.conversationID = uuid.NewString()
		s.messages = nil
		s.recentRefs, s.recentIDs = nil, nil
		s.clients = make(map[string]*entry)
		s.refs = make(map[string]*entry)
	}
	s.subID, s.expires = subID, expires
}

func (s *Store) Unsubscribe(subID string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.subID != subID {
		return
	}
	s.subID = ""
	s.refs = nil
	s.clients = nil
	s.recentRefs, s.recentIDs = nil, nil
	for _, m := range s.messages {
		if m.Status == "sending" {
			m.Status = "unknown"
		}
	}
}

func (s *Store) state() string {
	if s.subID == "" {
		return "disconnected"
	}
	if !s.now().Before(s.expires) {
		return "expired"
	}
	return "ready"
}

func (s *Store) Status() Status {
	s.mu.Lock()
	defer s.mu.Unlock()
	v := Status{Enabled: true, ConversationID: s.conversationID}
	for i := len(s.messages) - 1; i >= 0; i-- {
		if s.messages[i].Role == "dot" {
			v.LatestReplyID = s.messages[i].ID
			break
		}
	}
	return v
}

func (s *Store) Snapshot() Snapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.snapshot()
}

func (s *Store) snapshot() Snapshot {
	out := Snapshot{State: s.state(), ConversationID: s.conversationID, Messages: make([]Message, len(s.messages))}
	for i, v := range s.messages {
		out.Messages[i] = *v
		if out.State != "ready" && v.Status == "sending" {
			out.Messages[i].Status = "unknown"
		}
	}
	return out
}

func validBody(text string) bool {
	return strings.TrimSpace(text) != "" && len(text) <= 16000 && utf8.ValidString(text) && utf8.RuneCountInString(text) <= 4000 && !strings.ContainsRune(text, 0)
}

func (s *Store) append(m *Message) {
	m.CreatedAt = s.now().UTC().Format(time.RFC3339)
	if len(s.messages) >= historyLimit {
		s.messages[0] = nil
		s.messages = s.messages[1:]
	}
	s.messages = append(s.messages, m)
}

func (s *Store) Send(conversationID, clientID, text string) (Snapshot, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	id, err := uuid.Parse(clientID)
	if err != nil || id == uuid.Nil || !strings.EqualFold(clientID, id.String()) || !validBody(text) {
		return Snapshot{}, errInvalid
	}
	if conversationID != s.conversationID {
		return Snapshot{}, errStale
	}
	if s.state() != "ready" {
		return Snapshot{}, errUnavailable
	}
	text = strings.TrimSpace(text)
	key := id.String()
	if prev, ok := s.clients[key]; ok {
		if prev == nil || prev.message.Text != text {
			return Snapshot{}, errConflict
		}
		return s.snapshot(), nil
	}
	var bytes [16]byte
	if _, err = rand.Read(bytes[:]); err != nil {
		return Snapshot{}, errUnavailable
	}
	ref := "msg_" + hex.EncodeToString(bytes[:])
	select {
	case s.queue <- delivery{s.subID, ref}:
	default:
		return Snapshot{}, errBusy
	}
	m := &Message{ID: clientID, Role: "user", Text: text, Status: "sending"}
	e := &entry{message: m, updates: make(map[string][sha256.Size]byte)}
	if len(s.recentRefs) == referenceLimit {
		first := s.recentRefs[0]
		s.clients[strings.ToLower(s.refs[first].message.ID)] = nil
		delete(s.refs, first)
		s.recentRefs = s.recentRefs[1:]
	}
	if len(s.recentIDs) == retryLimit {
		delete(s.clients, s.recentIDs[0])
		s.recentIDs = s.recentIDs[1:]
	}
	s.recentRefs = append(s.recentRefs, ref)
	s.recentIDs = append(s.recentIDs, key)
	s.refs[ref] = e
	s.clients[key] = e
	s.append(m)
	return s.snapshot(), nil
}

func (s *Store) lookup(subID, ref string) *entry {
	if subID != s.subID || s.state() != "ready" {
		return nil
	}
	return s.refs[ref]
}

func (s *Store) delivered(d delivery, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	e := s.lookup(d.subID, d.ref)
	if e == nil || e.message.Status != "sending" {
		return
	}
	e.message.Status = "delivered"
	if err != nil {
		e.message.Status = "unknown"
	}
}

func (s *Store) Read(subID, ref string) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	e := s.lookup(subID, ref)
	if e == nil {
		return "", errUnavailable
	}
	if e.message.Status != "replied" {
		e.message.Status = "read"
	}
	return e.message.Text, nil
}

func (s *Store) Reply(subID, ref, updateID, text string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	e := s.lookup(subID, ref)
	if e == nil || (e.message.Status != "read" && e.message.Status != "replied") {
		return errUnavailable
	}
	if !validBody(text) {
		return errInvalid
	}
	// Some subscribers send only message_id and text for every update.
	// Keep these retries distinct from explicit, caller-assigned update IDs.
	digest := sha256.Sum256([]byte(text))
	if updateID == "" {
		updateID = ":" + hex.EncodeToString(digest[:])
	}
	if prev, ok := e.updates[updateID]; ok {
		if prev == digest {
			return nil
		}
		return errConflict
	}
	if len(e.updates) >= maxUpdates {
		return errBusy
	}
	e.updates[updateID] = digest
	e.message.Status = "replied"
	s.append(&Message{ID: uuid.NewString(), Role: "dot", Text: text, Status: "received", InReplyTo: e.message.ID})
	return nil
}
