package httpapi

import (
	"bufio"
	"bytes"
	"encoding/json"
	"image"
	"io"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/gaixianggeng/mimi-remote/internal/codexhistory"
)

// 只处理最终获准转发的 Codex 历史页。旧客户端仍读 path，新客户端先取短期媒体。
// 一页最多查一次本机索引、顺序读一次记录，不读取截图路径，也不接受客户端指定的记录文件。
func (p *appServerGatewayPolicy) restoreHistoryScreenshots(payload []byte, request appServerGatewayPendingHistoryRequest) ([]byte, func(time.Duration)) {
	r := p.router
	if p.runtimeID != appServerRuntimeCodexID || r == nil || r.historyMedia == nil || r.sessionFileGrants == nil ||
		request.threadID == "" || !bytes.Contains(payload, []byte(`"imageView"`)) {
		return payload, nil
	}
	home, local := r.cfg.EffectiveLocalCodexHome()
	if !local || !filepath.IsAbs(home) {
		return payload, nil
	}
	thread, ok := p.allowedThread(request.threadID)
	if !ok || thread.pushSeededOnly || thread.cwd == "" || thread.id != request.threadID {
		return payload, nil
	}
	var frame map[string]any
	decoder := json.NewDecoder(bytes.NewReader(payload))
	decoder.UseNumber()
	if decoder.Decode(&frame) != nil {
		return payload, nil
	}
	result, _ := frame["result"].(map[string]any)
	targets := historyScreenshotTargets(result, request, r.sessionFileGrants.lexicalRoots())
	if len(targets) == 0 {
		return payload, nil
	}

	path, ok := codexhistory.LookupRolloutPath(home, thread.id)
	if !ok || !strings.HasSuffix(filepath.Base(path), "-"+thread.id+".jsonl") {
		return payload, nil
	}
	root := filepath.Join(home, "sessions")
	file, err := openPreviewFileNoFollow(root, path)
	if err != nil {
		return payload, nil
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !fileOwnedByCurrentUserWithSingleLink(info) || info.Size() > screenshotScanLimit {
		return payload, nil
	}
	images := readHistoryScreenshots(file, thread, targets)
	if len(images) == 0 {
		return payload, nil
	}

	var blobs []preparedBlobInput
	var items []map[string]any
	for key, blob := range images {
		blobs = append(blobs, blob)
		items = append(items, targets[key])
	}
	batch, ok := r.historyMedia.reservePreparedBatch(blobs)
	if !ok {
		return payload, nil
	}
	for i, item := range items {
		item["historyMediaUrl"] = appServerHistoryMediaURLPrefix + batch.ids[i]
	}
	updated, err := json.Marshal(frame)
	if err != nil || (appServerGatewayHistoryResponseCapBytes > 0 && len(updated) > appServerGatewayHistoryResponseCapBytes) {
		batch.cancel()
		return payload, nil
	}
	return updated, batch.commit()
}

type screenshotKey struct {
	turn, item, path string
}

// 记录里是 file URL，App Server 的 LegacyAppPathString 也可能已转为绝对路径。
func screenshotPath(value string) string {
	if !strings.HasPrefix(value, "file:///") {
		return value
	}
	u, err := url.Parse(value)
	if err != nil || u.Host != "" || u.RawQuery != "" || u.Fragment != "" {
		return ""
	}
	return u.Path
}

func historyScreenshotTargets(result map[string]any, request appServerGatewayPendingHistoryRequest, roots []string) map[screenshotKey]map[string]any {
	targets := make(map[screenshotKey]map[string]any)
	add := func(turn string, value any) {
		item, _ := value.(map[string]any)
		if item["type"] != "imageView" || item["historyMediaUrl"] != nil {
			return
		}
		id, _ := item["id"].(string)
		path, _ := item["path"].(string)
		path = screenshotPath(path)
		clean, ok := sessionFileGrantPath(path)
		if turn != "" && id != "" && ok && clean == path && pathStrictlyWithinAny(roots, path) {
			targets[screenshotKey{turn, id, path}] = item
		}
	}
	data, _ := result["data"].([]any)
	switch request.method {
	case "thread/items/list":
		for _, value := range data {
			entry, _ := value.(map[string]any)
			turn, _ := entry["turnId"].(string)
			add(turn, entry["item"])
		}
		return targets
	case "thread/read", "thread/resume":
		thread, _ := result["thread"].(map[string]any)
		if thread["id"] != request.threadID {
			return nil
		}
		data, _ = thread["turns"].([]any)
	case "thread/turns/list":
	default:
		return nil
	}
	for _, value := range data {
		turn, _ := value.(map[string]any)
		id, _ := turn["id"].(string)
		items, _ := turn["items"].([]any)
		for _, item := range items {
			add(id, item)
		}
	}
	return targets
}

// 历史媒体是附加能力。超出扫描预算或记录格式无法核对时，沿用原路径预览。
const screenshotScanLimit = 32 << 20

type screenshotRecord struct {
	Type    string
	Payload struct {
		Type     string
		ID       string
		Cwd      string
		ThreadID string `json:"thread_id"`
		TurnID   string `json:"turn_id"`
		Item     struct{ Type, ID, Path string }
		Name     string
		Input    string
		CallID   string `json:"call_id"`
		Metadata struct {
			TurnID string `json:"turn_id"`
		} `json:"internal_chat_message_metadata_passthrough"`
		Output json.RawMessage
	}
}

// exec 可在一次调用里顺序查看多张图。仅对直接逐张输出的调用按顺序配对，
// 并发、交错调用、图片数不一致时不猜测归属。分页只返回其中一张时也要计入其它位置。
var directScreenshotOutput = regexp.MustCompile(`\bimage\s*\(\s*await\s+tools\.view_image\s*\(`)

var imageOutput = regexp.MustCompile(`\bimage\s*\(`)

func sequentialScreenshotCall(input string) bool {
	if !strings.Contains(input, "tools.view_image") || strings.Contains(input, "Promise.") {
		return false
	}
	direct := len(directScreenshotOutput.FindAllStringIndex(input, -1))
	return direct > 0 && direct == strings.Count(input, "tools.view_image") && direct == len(imageOutput.FindAllStringIndex(input, -1))
}

func readHistoryScreenshots(reader io.Reader, thread appServerGatewayAllowedThread, targets map[screenshotKey]map[string]any) map[screenshotKey]preparedBlobInput {
	scanner := bufio.NewScanner(io.LimitReader(reader, screenshotScanLimit))
	scanner.Buffer(make([]byte, 64<<10), 12<<20)
	var meta screenshotRecord
	if !scanner.Scan() || json.Unmarshal(scanner.Bytes(), &meta) != nil || meta.Type != "session_meta" ||
		meta.Payload.ID != thread.id || filepath.Clean(meta.Payload.Cwd) != thread.cwd {
		return nil
	}
	images := make(map[screenshotKey]preparedBlobInput)
	var batchID, turn string
	var views []screenshotKey
	for scanner.Scan() {
		line := scanner.Bytes()
		// 没有待配对的查看操作时跳过其它工具的大段输出和用户图片。
		if batchID == "" && len(views) == 0 && !bytes.Contains(line, []byte("view_image")) && !bytes.Contains(line, []byte(`"ImageView"`)) {
			continue
		}
		var record screenshotRecord
		if json.Unmarshal(line, &record) != nil {
			break
		}
		event := record.Payload
		if record.Type == "event_msg" && event.Type == "item_completed" && event.Item.Type == "ImageView" {
			if event.ThreadID != thread.id || event.TurnID == "" || (batchID != "" && event.TurnID != turn) {
				batchID, views = "", nil
				continue
			}
			key := screenshotKey{event.TurnID, event.Item.ID, screenshotPath(event.Item.Path)}
			if batchID != "" {
				views = append(views, key)
			} else {
				// 原生 view_image 的输出可按调用 ID 直接关联，不依赖同名文件的出现顺序。
				views = []screenshotKey{key}
			}
			continue
		}
		if record.Type != "response_item" {
			continue
		}
		if len(views) > 0 {
			batch := batchID != "" && event.Type == "custom_tool_call_output" && event.CallID == batchID && event.Metadata.TurnID == turn
			single := batchID == "" && event.Type == "function_call_output" && event.CallID == views[0].item &&
				(event.Metadata.TurnID == "" || event.Metadata.TurnID == views[0].turn)
			if batch || single {
				matchScreenshotOutput(event.Output, views, targets, images)
				if len(images) == len(targets) {
					break
				}
			}
		}
		batchID, views = "", nil
		if event.Type == "custom_tool_call" && event.Name == "exec" && event.Metadata.TurnID != "" && sequentialScreenshotCall(event.Input) {
			batchID, turn = event.CallID, event.Metadata.TurnID
		}
	}
	return images
}

func matchScreenshotOutput(output []byte, views []screenshotKey, targets map[screenshotKey]map[string]any, images map[screenshotKey]preparedBlobInput) {
	var parts []struct {
		Type string
		URL  string `json:"image_url"`
	}
	if json.Unmarshal(output, &parts) != nil {
		return
	}
	var urls []string
	for _, part := range parts {
		if part.Type == "input_image" {
			urls = append(urls, part.URL)
		}
	}
	if len(urls) != len(views) {
		return
	}
	for i, key := range views {
		if targets[key] == nil {
			continue
		}
		mime, data, ok := decodeHistoryImageDataURL(urls[i])
		if !ok {
			continue
		}
		config, format, err := image.DecodeConfig(bytes.NewReader(data))
		if err != nil || !withinImagePreviewBudget(config) || mime != "image/"+format {
			continue
		}
		images[key] = preparedBlobInput{contentType: mime, data: data}
	}
}
