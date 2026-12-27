package httpapi

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/gaixianggeng/mimi-remote/internal/codexhistory"
)

const (
	forkMetaMaxLine           = 1 << 20
	forkParentMaxLine         = 4 << 20
	forkBaseMaxBytes          = int64(64 << 20)
	forkBaseMaxLines          = int64(1 << 20)
	forkMaxMarkersPerItem     = 12
	forkMaxCompletionsPerTurn = 8
	htmlForkPageMaxItems      = 12
	htmlForkPageMaxMarkers    = 32
)

var errForkRolloutLineTooLong = errors.New("fork rollout line exceeds limit")

// 只保留核对一条消息所需的持久信息。读图时重新读取记录行核对内容，
// 不把整份 rollout 的索引放到每个临时引用上。
type htmlForkGrantProof struct {
	parentThreadID string
	parentPath     string
	parentInfo     os.FileInfo
	childPath      string
	childInfo      os.FileInfo
	forkOrdinal    int64
	baseBytes      int64
	targetOrdinal  int64
	targetOffset   int64
	targetSize     int
	taskOrdinal    int64
	taskOffset     int64
	taskSize       int
	contentHash    [32]byte
	contentLen     int
}

type htmlForkItemKey struct {
	turnID string
	itemID string
}

type htmlForkMarker struct {
	path   string
	anchor int
}

type htmlForkCandidateMarker struct {
	path     string
	anchor   int
	threadID string
}

type htmlForkCandidate struct {
	contentHash [32]byte
	contentLen  int
	markers     []htmlForkCandidateMarker
}

type htmlForkMarkerKey struct {
	turnID string
	itemID string
	path   string
	anchor int
}

type forkRolloutMeta struct {
	id                string
	cwd               string
	creatorUserID     string
	creatorAccountID  string
	forkedFromID      string
	forkedFromOrdinal int64
	baseOffset        int64
}

type forkCandidateGroup struct {
	contentHash [32]byte
	contentLen  int
	markers     []htmlForkMarker
}

type forkTarget struct {
	ordinal     int64
	lineOffset  int64
	lineSize    int
	contentHash [32]byte
	contentLen  int
	markers     []htmlForkMarker
	valid       bool
	ambiguous   bool
}

type forkCompletion struct {
	ordinal     int64
	lineOffset  int64
	lineSize    int
	contentHash [32]byte
	contentLen  int
}

func validForkIdentifier(value string) bool {
	return value != "" && len(value) <= 256 && strings.TrimSpace(value) == value &&
		!strings.ContainsAny(value, "\x00\r\n/\\")
}

func validForkAccountValue(value string) bool {
	return value != "" && len(value) <= 512 && !strings.ContainsAny(value, "\x00\r\n")
}

func openForkRolloutFile(home, threadID string) (string, *os.File, os.FileInfo, bool) {
	if home == "" || !validForkIdentifier(threadID) {
		return "", nil, nil, false
	}
	path, ok := codexhistory.LookupRolloutPath(home, threadID)
	if !ok || !strings.HasSuffix(filepath.Base(path), "-"+threadID+".jsonl") {
		return "", nil, nil, false
	}
	root := filepath.Join(home, "sessions")
	file, err := openPreviewFileNoFollow(root, path)
	if err != nil {
		return "", nil, nil, false
	}
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || !fileOwnedByCurrentUserWithSingleLink(info) {
		_ = file.Close()
		return "", nil, nil, false
	}
	return path, file, info, true
}

func readForkRolloutLine(reader *bufio.Reader, max int) ([]byte, error) {
	var line []byte
	for {
		fragment, err := reader.ReadSlice('\n')
		if len(line)+len(fragment) > max {
			return nil, errForkRolloutLineTooLong
		}
		if err == nil {
			if line == nil {
				return fragment, nil
			}
			return append(line, fragment...), nil
		}
		if err == bufio.ErrBufferFull {
			line = append(line, fragment...)
			continue
		}
		return nil, err
	}
}

func parseForkMetaFromFile(file *os.File, child bool) (forkRolloutMeta, bool) {
	reader := bufio.NewReaderSize(io.NewSectionReader(file, 0, forkMetaMaxLine+1), 64<<10)
	line, err := readForkRolloutLine(reader, forkMetaMaxLine)
	if err != nil || len(line) == 0 || line[len(line)-1] != '\n' {
		return forkRolloutMeta{}, false
	}
	return parseForkRolloutMeta(line, child)
}

func rolloutLineOrdinal(line []byte) (int64, bool) {
	var probe struct {
		Ordinal *int64 `json:"ordinal"`
	}
	if json.Unmarshal(line, &probe) != nil || probe.Ordinal == nil || *probe.Ordinal < 0 {
		return 0, false
	}
	return *probe.Ordinal, true
}

// encoding/json 合并重复字段，不能让互相矛盾的记录成为授权依据。
// 只对实际用作证据的几行检查键名，不展开整个历史页的所有事件。
func decodeForkEvidence(line []byte, target any) bool {
	if json.Unmarshal(line, target) != nil {
		return false
	}
	decoder := json.NewDecoder(bytes.NewReader(line))
	decoder.UseNumber()
	return forkKeysUnique(decoder, 0)
}

func forkKeysUnique(decoder *json.Decoder, depth int) bool {
	token, err := decoder.Token()
	if err != nil || depth > 64 {
		return false
	}
	if token != json.Delim('{') && token != json.Delim('[') {
		return true
	}
	keys := make(map[string]bool)
	for decoder.More() {
		if token == json.Delim('{') {
			name, err := decoder.Token()
			key, ok := name.(string)
			key = strings.ToUpper(key)
			if err != nil || !ok || keys[key] {
				return false
			}
			keys[key] = true
		}
		if !forkKeysUnique(decoder, depth+1) {
			return false
		}
	}
	_, err = decoder.Token()
	return err == nil
}

func parseForkRolloutMeta(line []byte, child bool) (forkRolloutMeta, bool) {
	var raw struct {
		Type    *string `json:"type"`
		Ordinal *int64  `json:"ordinal"`
		Payload *struct {
			ID                         *string `json:"id"`
			CWD                        *string `json:"cwd"`
			AccountScoped              *bool   `json:"account_scoped"`
			CreatorUserID              *string `json:"creator_user_id"`
			CreatorAccountID           *string `json:"creator_account_id"`
			HistoryMode                *string `json:"history_mode"`
			ForkedFromID               *string `json:"forked_from_id"`
			ForkedFromOrdinalExclusive *int64  `json:"forked_from_ordinal_exclusive"`
			HistoryBase                *struct {
				ThreadID            *string `json:"thread_id"`
				EndOrdinalExclusive *int64  `json:"end_ordinal_exclusive"`
				EndByteOffset       *int64  `json:"end_byte_offset"`
			} `json:"history_base"`
		} `json:"payload"`
	}
	if !decodeForkEvidence(line, &raw) || raw.Type == nil || *raw.Type != "session_meta" ||
		raw.Ordinal == nil || *raw.Ordinal < 0 || raw.Payload == nil {
		return forkRolloutMeta{}, false
	}
	payload := raw.Payload
	if payload.ID == nil || !validForkIdentifier(*payload.ID) || payload.CWD == nil ||
		*payload.CWD == "" || strings.ContainsAny(*payload.CWD, "\x00\r\n") ||
		payload.AccountScoped == nil || !*payload.AccountScoped ||
		payload.CreatorUserID == nil || !validForkAccountValue(*payload.CreatorUserID) ||
		payload.CreatorAccountID == nil || !validForkAccountValue(*payload.CreatorAccountID) {
		return forkRolloutMeta{}, false
	}
	meta := forkRolloutMeta{
		id:               *payload.ID,
		cwd:              *payload.CWD,
		creatorUserID:    *payload.CreatorUserID,
		creatorAccountID: *payload.CreatorAccountID,
	}
	forkFields := payload.ForkedFromID != nil || payload.ForkedFromOrdinalExclusive != nil || payload.HistoryBase != nil
	if !child {
		// 父会话若自身也是分支，无法把其前缀记录当成本会话的直接继承来源。
		if *raw.Ordinal != 0 || forkFields {
			return forkRolloutMeta{}, false
		}
		return meta, true
	}
	if *raw.Ordinal <= 0 || *raw.Ordinal > forkBaseMaxLines || !forkFields ||
		payload.HistoryMode == nil || *payload.HistoryMode != "paginated" ||
		payload.ForkedFromID == nil || !validForkIdentifier(*payload.ForkedFromID) ||
		*payload.ForkedFromID == meta.id || payload.ForkedFromOrdinalExclusive == nil ||
		payload.HistoryBase == nil || payload.HistoryBase.ThreadID == nil ||
		!validForkIdentifier(*payload.HistoryBase.ThreadID) ||
		payload.HistoryBase.EndOrdinalExclusive == nil || payload.HistoryBase.EndByteOffset == nil {
		return forkRolloutMeta{}, false
	}
	ordinal := *payload.ForkedFromOrdinalExclusive
	baseBytes := *payload.HistoryBase.EndByteOffset
	if ordinal != *raw.Ordinal || *payload.HistoryBase.EndOrdinalExclusive != ordinal ||
		*payload.HistoryBase.ThreadID != *payload.ForkedFromID ||
		baseBytes <= 0 || baseBytes > forkBaseMaxBytes || baseBytes < ordinal {
		return forkRolloutMeta{}, false
	}
	meta.forkedFromID = *payload.ForkedFromID
	meta.forkedFromOrdinal = ordinal
	meta.baseOffset = baseBytes
	return meta, true
}

func parseForkItemCompletedLine(line []byte, parentID string, expectedOrdinal, lineOffset int64, lineSize int) (htmlForkItemKey, *forkTarget, bool) {
	var event struct {
		Type    *string `json:"type"`
		Ordinal *int64  `json:"ordinal"`
		Payload *struct {
			Type     *string `json:"type"`
			ThreadID *string `json:"thread_id"`
			TurnID   *string `json:"turn_id"`
			Item     *struct {
				Type    *string `json:"type"`
				ID      *string `json:"id"`
				Phase   *string `json:"phase"`
				Content []struct {
					Type *string `json:"type"`
					Text *string `json:"text"`
				} `json:"content"`
			} `json:"item"`
		} `json:"payload"`
	}
	if !decodeForkEvidence(line, &event) || event.Type == nil || *event.Type != "event_msg" ||
		event.Ordinal == nil || *event.Ordinal != expectedOrdinal || event.Payload == nil {
		return htmlForkItemKey{}, nil, false
	}
	payload := event.Payload
	if payload.Type == nil || *payload.Type != "item_completed" ||
		payload.ThreadID == nil || *payload.ThreadID != parentID ||
		payload.TurnID == nil || !validForkIdentifier(*payload.TurnID) ||
		payload.Item == nil || payload.Item.Type == nil || *payload.Item.Type != "AgentMessage" ||
		payload.Item.ID == nil || !validForkIdentifier(*payload.Item.ID) {
		return htmlForkItemKey{}, nil, false
	}
	key := htmlForkItemKey{turnID: *payload.TurnID, itemID: *payload.Item.ID}
	target := &forkTarget{ordinal: expectedOrdinal, lineOffset: lineOffset, lineSize: lineSize}
	if payload.Item.Phase != nil && *payload.Item.Phase == "final_answer" &&
		len(payload.Item.Content) == 1 && payload.Item.Content[0].Type != nil &&
		*payload.Item.Content[0].Type == "Text" && payload.Item.Content[0].Text != nil {
		text := *payload.Item.Content[0].Text
		target.contentHash = sha256.Sum256([]byte(text))
		target.contentLen = len(text)
		rewriteHTMLMarkers(text, func(path string, ordinal int) string {
			if ordinal < forkMaxMarkersPerItem {
				target.markers = append(target.markers, htmlForkMarker{path: path, anchor: ordinal})
			}
			return ""
		})
		target.valid = true
	}
	return key, target, true
}

func parseForkTaskCompleteLine(line []byte, parentID string, expectedOrdinal, lineOffset int64, lineSize int) (string, forkCompletion, bool) {
	var event struct {
		Type    *string `json:"type"`
		Ordinal *int64  `json:"ordinal"`
		Payload *struct {
			Type             *string `json:"type"`
			ThreadID         *string `json:"thread_id"`
			TurnID           *string `json:"turn_id"`
			LastAgentMessage *string `json:"last_agent_message"`
		} `json:"payload"`
	}
	if !decodeForkEvidence(line, &event) || event.Type == nil || *event.Type != "event_msg" ||
		event.Ordinal == nil || *event.Ordinal != expectedOrdinal || event.Payload == nil {
		return "", forkCompletion{}, false
	}
	payload := event.Payload
	if payload.Type == nil || *payload.Type != "task_complete" ||
		payload.TurnID == nil || !validForkIdentifier(*payload.TurnID) ||
		payload.LastAgentMessage == nil ||
		(payload.ThreadID != nil && *payload.ThreadID != "" && *payload.ThreadID != parentID) {
		return "", forkCompletion{}, false
	}
	text := *payload.LastAgentMessage
	return *payload.TurnID, forkCompletion{
		ordinal: expectedOrdinal, lineOffset: lineOffset, lineSize: lineSize,
		contentHash: sha256.Sum256([]byte(text)), contentLen: len(text),
	}, true
}

func mentionsForkItem(line []byte, keys []htmlForkItemKey) bool {
	for _, key := range keys {
		if bytes.Contains(line, []byte(key.turnID)) && bytes.Contains(line, []byte(key.itemID)) {
			return true
		}
	}
	return false
}

func mentionsForkTurn(line []byte, turns map[string]struct{}) bool {
	for turnID := range turns {
		if bytes.Contains(line, []byte(turnID)) {
			return true
		}
	}
	return false
}

func scanForkParentPrefix(
	file *os.File, parentID, authorizedCwd string, childMeta forkRolloutMeta,
	groups map[htmlForkItemKey]forkCandidateGroup,
) (map[htmlForkItemKey]*forkTarget, map[string][]forkCompletion, bool) {
	byteOffset := childMeta.baseOffset
	ordinalCount := childMeta.forkedFromOrdinal
	if byteOffset <= 0 || byteOffset > forkBaseMaxBytes || ordinalCount <= 0 ||
		ordinalCount > forkBaseMaxLines || ordinalCount > byteOffset {
		return nil, nil, false
	}
	reader := bufio.NewReaderSize(io.NewSectionReader(file, 0, byteOffset), 64<<10)
	keys := make([]htmlForkItemKey, 0, len(groups))
	candidateTurns := make(map[string]struct{})
	for key := range groups {
		keys = append(keys, key)
		candidateTurns[key.turnID] = struct{}{}
	}
	targets := make(map[htmlForkItemKey]*forkTarget)
	completions := make(map[string][]forkCompletion)
	var consumed int64
	for ordinal := int64(0); ordinal < ordinalCount; ordinal++ {
		lineOffset := consumed
		line, err := readForkRolloutLine(reader, forkParentMaxLine)
		if err != nil || len(line) == 0 || line[len(line)-1] != '\n' {
			return nil, nil, false
		}
		consumed += int64(len(line))
		if consumed > byteOffset {
			return nil, nil, false
		}
		got, ok := rolloutLineOrdinal(line)
		if !ok || got != ordinal {
			return nil, nil, false
		}
		if ordinal == 0 {
			meta, ok := parseForkRolloutMeta(line, false)
			if !ok || meta.id != parentID || meta.cwd != authorizedCwd ||
				meta.creatorUserID != childMeta.creatorUserID ||
				meta.creatorAccountID != childMeta.creatorAccountID {
				return nil, nil, false
			}
			continue
		}
		if bytes.Contains(line, []byte(`"item_completed"`)) &&
			bytes.Contains(line, []byte(`"AgentMessage"`)) && mentionsForkItem(line, keys) {
			key, target, matched := parseForkItemCompletedLine(line, parentID, ordinal, lineOffset, len(line))
			if matched {
				if _, wanted := groups[key]; wanted {
					if existing := targets[key]; existing != nil {
						existing.ambiguous = true
					} else {
						targets[key] = target
					}
				}
			}
		}
		if bytes.Contains(line, []byte(`"task_complete"`)) &&
			bytes.Contains(line, []byte(`"last_agent_message"`)) && mentionsForkTurn(line, candidateTurns) {
			turnID, completion, matched := parseForkTaskCompleteLine(line, parentID, ordinal, lineOffset, len(line))
			if matched {
				if _, wanted := candidateTurns[turnID]; wanted {
					if len(completions[turnID]) >= forkMaxCompletionsPerTurn {
						return nil, nil, false
					}
					completions[turnID] = append(completions[turnID], completion)
				}
			}
		}
	}
	if consumed != byteOffset {
		return nil, nil, false
	}
	return targets, completions, true
}

// 一页只扫描一次分叉点之前的记录，且只收集当页提到的候选消息。
func proveForkRolloutPage(
	home, forkThreadID, authorizedCwd string, candidates map[htmlForkItemKey]*htmlForkCandidate,
) htmlForkPageProof {
	if home == "" || !validForkIdentifier(forkThreadID) || authorizedCwd == "" ||
		!filepath.IsAbs(authorizedCwd) || len(candidates) == 0 ||
		len(candidates) > htmlForkPageMaxItems {
		return nil
	}
	childPath, childFile, childInfo, ok := openForkRolloutFile(home, forkThreadID)
	if !ok {
		return nil
	}
	childMeta, ok := parseForkMetaFromFile(childFile, true)
	_ = childFile.Close()
	if !ok || childMeta.id != forkThreadID || childMeta.cwd != authorizedCwd {
		return nil
	}
	parentID := childMeta.forkedFromID
	groups := make(map[htmlForkItemKey]forkCandidateGroup)
	for key, candidate := range candidates {
		group := forkCandidateGroup{contentHash: candidate.contentHash, contentLen: candidate.contentLen}
		for _, marker := range candidate.markers {
			if marker.threadID == parentID {
				group.markers = append(group.markers, htmlForkMarker{path: marker.path, anchor: marker.anchor})
			}
		}
		if len(group.markers) > 0 {
			groups[key] = group
		}
	}
	if len(groups) == 0 {
		return nil
	}
	parentPath, parentFile, parentInfo, ok := openForkRolloutFile(home, parentID)
	if !ok || parentInfo.Size() < childMeta.baseOffset {
		if parentFile != nil {
			_ = parentFile.Close()
		}
		return nil
	}
	defer parentFile.Close()
	targets, completions, ok := scanForkParentPrefix(parentFile, parentID, authorizedCwd, childMeta, groups)
	if !ok {
		return nil
	}
	proofs := make(map[htmlForkMarkerKey]htmlForkGrantProof)
	for key, group := range groups {
		target := targets[key]
		if target == nil || !target.valid || target.ambiguous ||
			target.contentHash != group.contentHash || target.contentLen != group.contentLen {
			continue
		}
		if slices.ContainsFunc(group.markers, func(marker htmlForkMarker) bool {
			return !slices.Contains(target.markers, marker)
		}) {
			continue
		}
		turnCompletions := completions[key.turnID]
		if len(turnCompletions) != 1 {
			continue
		}
		completion := turnCompletions[0]
		if completion.ordinal <= target.ordinal ||
			completion.contentHash != group.contentHash || completion.contentLen != group.contentLen {
			continue
		}
		proof := htmlForkGrantProof{
			parentThreadID: parentID,
			parentPath:     parentPath,
			parentInfo:     parentInfo,
			childPath:      childPath,
			childInfo:      childInfo,
			forkOrdinal:    childMeta.forkedFromOrdinal,
			baseBytes:      childMeta.baseOffset,
			targetOrdinal:  target.ordinal,
			targetOffset:   target.lineOffset,
			targetSize:     target.lineSize,
			taskOrdinal:    completion.ordinal,
			taskOffset:     completion.lineOffset,
			taskSize:       completion.lineSize,
			contentHash:    group.contentHash,
			contentLen:     group.contentLen,
		}
		for _, marker := range group.markers {
			proofs[htmlForkMarkerKey{
				turnID: key.turnID, itemID: key.itemID, path: marker.path, anchor: marker.anchor,
			}] = proof
		}
	}
	return proofs
}

func readForkLineAt(file *os.File, offset int64, size int) ([]byte, error) {
	if file == nil || offset < 0 || size <= 0 || size > forkParentMaxLine {
		return nil, errForkRolloutLineTooLong
	}
	line := make([]byte, size)
	n, err := file.ReadAt(line, offset)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	if n != size || line[size-1] != '\n' {
		return nil, io.ErrUnexpectedEOF
	}
	return line, nil
}

func verifyForkGrantProof(
	home, forkThreadID, authorizedCwd, path string, descriptor htmlBlock, proof *htmlForkGrantProof,
) bool {
	if home == "" || !validForkIdentifier(forkThreadID) || authorizedCwd == "" ||
		!filepath.IsAbs(authorizedCwd) || proof == nil || proof.parentThreadID == "" ||
		proof.parentThreadID == forkThreadID || descriptor.Kind != "html" ||
		descriptor.ThreadID != forkThreadID || !validForkIdentifier(descriptor.TurnID) ||
		!validForkIdentifier(descriptor.ItemID) || descriptor.Anchor < 0 ||
		descriptor.Anchor >= forkMaxMarkersPerItem ||
		proof.forkOrdinal <= 0 || proof.forkOrdinal > forkBaseMaxLines ||
		proof.baseBytes <= 0 || proof.baseBytes > forkBaseMaxBytes ||
		proof.targetOrdinal <= 0 || proof.targetOrdinal >= proof.forkOrdinal ||
		proof.taskOrdinal <= proof.targetOrdinal || proof.taskOrdinal >= proof.forkOrdinal ||
		proof.targetOffset < 0 || proof.targetSize <= 0 || proof.targetSize > forkParentMaxLine ||
		proof.taskOffset < 0 || proof.taskSize <= 0 || proof.taskSize > forkParentMaxLine ||
		proof.taskOffset <= proof.targetOffset ||
		proof.targetOffset+int64(proof.targetSize) > proof.baseBytes ||
		proof.taskOffset+int64(proof.taskSize) > proof.baseBytes {
		return false
	}
	parentPath, parentFile, parentInfo, ok := openForkRolloutFile(home, proof.parentThreadID)
	if !ok || parentPath != proof.parentPath || proof.parentInfo == nil ||
		!os.SameFile(proof.parentInfo, parentInfo) ||
		parentInfo.Size() < proof.parentInfo.Size() || parentInfo.Size() < proof.baseBytes {
		if parentFile != nil {
			_ = parentFile.Close()
		}
		return false
	}
	defer parentFile.Close()
	childPath, childFile, childInfo, ok := openForkRolloutFile(home, forkThreadID)
	if !ok || childPath != proof.childPath || proof.childInfo == nil ||
		!os.SameFile(proof.childInfo, childInfo) || childInfo.Size() < proof.childInfo.Size() {
		if childFile != nil {
			_ = childFile.Close()
		}
		return false
	}
	childMeta, ok := parseForkMetaFromFile(childFile, true)
	_ = childFile.Close()
	if !ok || childMeta.id != forkThreadID || childMeta.cwd != authorizedCwd ||
		childMeta.forkedFromID != proof.parentThreadID ||
		childMeta.forkedFromOrdinal != proof.forkOrdinal ||
		childMeta.baseOffset != proof.baseBytes {
		return false
	}
	parentMeta, ok := parseForkMetaFromFile(parentFile, false)
	if !ok || parentMeta.id != proof.parentThreadID || parentMeta.cwd != authorizedCwd ||
		parentMeta.creatorUserID != childMeta.creatorUserID ||
		parentMeta.creatorAccountID != childMeta.creatorAccountID {
		return false
	}
	line, err := readForkLineAt(parentFile, proof.targetOffset, proof.targetSize)
	if err != nil {
		return false
	}
	key, target, matched := parseForkItemCompletedLine(
		line, proof.parentThreadID, proof.targetOrdinal, proof.targetOffset, proof.targetSize,
	)
	if !matched || key.turnID != descriptor.TurnID || key.itemID != descriptor.ItemID ||
		target == nil || !target.valid || target.ambiguous ||
		target.contentHash != proof.contentHash || target.contentLen != proof.contentLen ||
		!slices.Contains(target.markers, htmlForkMarker{path: path, anchor: descriptor.Anchor}) {
		return false
	}
	taskLine, err := readForkLineAt(parentFile, proof.taskOffset, proof.taskSize)
	if err != nil {
		return false
	}
	turnID, completion, matched := parseForkTaskCompleteLine(
		taskLine, proof.parentThreadID, proof.taskOrdinal, proof.taskOffset, proof.taskSize,
	)
	return matched && turnID == descriptor.TurnID &&
		completion.contentHash == proof.contentHash && completion.contentLen == proof.contentLen
}
