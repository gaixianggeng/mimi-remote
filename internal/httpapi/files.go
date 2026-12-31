package httpapi

import (
	"errors"
	"io"
	"io/fs"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"

	"github.com/gaixianggeng/mimi-remote/internal/doctor"
)

// pathAccessDeniedMessage 区分“路径不在 allowlist / 不存在”与“OS 拒绝访问”。
// macOS 上照片图库（.photoslibrary）、Mail 等 TCC 保护目录：路径能 stat/EvalSymlinks，
// 但 open/read 会以 EPERM 失败。这不是授权范围问题，应返回与当前平台匹配的可操作提示，
// 避免用户误以为要改 browse_roots。
func pathAccessDeniedMessage(err error) (string, bool) {
	if !errors.Is(err, fs.ErrPermission) {
		return "", false
	}
	if runtime.GOOS == "darwin" {
		if doctor.FileAccessPermissionsOwnedByMacApp() {
			return "agentd 无法访问该路径：可能是 macOS 隐私保护目录。“照片”图库请在 Mac 上打开 Mimi Remote Mac 的 设置 → 文件访问 允许；其他受保护目录请在 系统设置 → 隐私与安全性 → 完全磁盘访问 中添加 Mimi Remote Mac，然后重试。", true
		}
		return "agentd 无法访问该路径：可能是 macOS 隐私保护目录（如“照片”图库）。请在 系统设置 → 隐私与安全性 → 完全磁盘访问 中添加 agentd，然后重启服务后重试。", true
	}
	return "agentd 无法访问该路径：操作系统拒绝了读取权限。请检查 agentd 运行用户对该路径及其父目录的读取权限，并重启服务后重试。", true
}

// filePreviewMaxBytes 限制单个预览文件大小。QuickLook 适合查看产物，不适合把大文件当下载通道。
var filePreviewMaxBytes int64 = 20 << 20

type fileReadRequest struct {
	Path string `json:"path"`
}

// 文件读取失败的稳定错误码。HTTP 状态保持旧客户端可理解（越界、缺失和权限都仍是 403），
// 新客户端按 code 与 permission_domain 给出准确提示，不再把所有 403 覆盖成同一句话。
const (
	fileReadCodePathOutsideScope = "path_outside_scope"
	fileReadCodeAccessDenied     = "file_access_denied"
	fileReadCodeNotFound         = "file_not_found"
	fileReadCodeReadFailed       = "file_read_failed"
)

type fileReadErrorResponse struct {
	Error            string `json:"error"`
	Code             string `json:"code"`
	PermissionDomain string `json:"permission_domain,omitempty"`
	Action           string `json:"action,omitempty"`
}

// 直接交给 encoding/json 写标准 Base64，避免先构造大字符串再做 JSON 转义扫描。
type fileReadPayload struct {
	Path              string `json:"path"`
	Name              string `json:"name"`
	ContentType       string `json:"content_type"`
	Size              int64  `json:"size"`
	Content           []byte `json:"content_base64"`
	OriginalByteCount int64  `json:"original_byte_count,omitempty"`
	ContentVersion    string `json:"contentVersion,omitempty"`
}

// nil 切片会被编码为 null，空文件按既有协议必须是空字符串。
func fileReadContent(data []byte) []byte {
	if data == nil {
		return []byte{}
	}
	return data
}

type fileReadResolvedPath struct {
	realPath              string
	photosDerivativeImage bool
	codexClipboardImage   bool
	// verifiedFile 非空时只能经 fd 读取解析阶段校验过的同一个文件，不按路径重新跟随链接。
	verifiedFile os.FileInfo
	// trustedRoot 是解析阶段确认的授权根（已解析符号链接）；读取时从这里逐级 O_NOFOLLOW 打开。
	trustedRoot string
	// relaxOwnerAndLinkCheck 为 true 时不要求读取的文件由当前用户拥有且只有一个链接。
	// 默认严格：新的特例漏设字段时按严格规则拒绝，只有照片图库特例显式放宽。
	relaxOwnerAndLinkCheck bool
	// requiredContentType 非空时，文件头识别出的 MIME 必须与之完全一致，不能只相信扩展名。
	requiredContentType string
	// maxBytes 为特例路径收紧的大小上限；0 表示沿用 filePreviewMaxBytes。
	maxBytes int64
}

var filePreviewImageExtensions = map[string]struct{}{
	".gif":  {},
	".heic": {},
	".jpeg": {},
	".jpg":  {},
	".png":  {},
	".webp": {},
}

var codexClipboardImageExtensions = map[string]struct{}{
	".jpeg": {},
	".jpg":  {},
	".png":  {},
}

func (r *Router) fileReadHandler(w http.ResponseWriter, req *http.Request) {
	if req.Method != http.MethodPost {
		methodNotAllowed(w)
		return
	}

	var payload fileReadRequest
	if !decodeJSONRequest(w, req, &payload) {
		return
	}

	path := browserRequestPath(payload.Path)
	if path == "" {
		writeError(w, http.StatusBadRequest, "path 不能为空")
		return
	}
	resolved, resolveErr := r.resolveReadableFilePath(path)
	if resolveErr != nil {
		r.writeFileReadError(w, path, resolveErr)
		return
	}
	realPath := resolved.realPath
	stat, err := os.Stat(realPath)
	if err != nil {
		r.writeFileReadError(w, path, err)
		return
	}
	if stat.IsDir() {
		writeError(w, http.StatusBadRequest, "路径不是文件")
		return
	}
	if !stat.Mode().IsRegular() {
		writeError(w, http.StatusBadRequest, "仅支持普通文件预览")
		return
	}
	maxBytes := filePreviewMaxBytes
	if resolved.maxBytes > 0 && resolved.maxBytes < maxBytes {
		maxBytes = resolved.maxBytes
	}
	if rawLimit := strings.TrimSpace(req.URL.Query().Get("max_bytes")); rawLimit != "" {
		requestedMax, parseErr := strconv.ParseInt(rawLimit, 10, 64)
		if parseErr != nil || requestedMax <= 0 {
			writeError(w, http.StatusBadRequest, "max_bytes 必须是正整数")
			return
		}
		if requestedMax < maxBytes {
			maxBytes = requestedMax
		}
	}
	if stat.Size() > maxBytes {
		writeError(w, http.StatusRequestEntityTooLarge, "文件过大，暂不支持预览")
		return
	}

	var data []byte
	if resolved.verifiedFile != nil {
		data, err = readVerifiedPreviewFile(realPath, resolved, maxBytes)
	} else {
		// The file can grow after Stat. Read one extra byte to reject, never truncate.
		file, openErr := os.Open(realPath)
		if openErr != nil {
			r.writeFileReadError(w, path, openErr)
			return
		}
		data, err = io.ReadAll(io.LimitReader(file, maxBytes+1))
		file.Close()
	}
	if err != nil {
		r.writeFileReadError(w, path, err)
		return
	}
	if int64(len(data)) > maxBytes {
		writeError(w, http.StatusRequestEntityTooLarge, "文件过大，暂不支持预览")
		return
	}
	contentType := detectFileContentType(realPath, data)
	if resolved.codexClipboardImage {
		// 剪贴板临时目录不属于项目授权根，不能只相信扩展名；必须用文件头再次确认。
		contentType = detectFileContentTypeFromBytes(data)
	}
	if resolved.requiredContentType != "" {
		contentType = detectFileContentTypeFromBytes(data)
		if contentType != resolved.requiredContentType {
			writeError(w, http.StatusBadRequest, "仅支持图片预览")
			return
		}
	}
	if (resolved.photosDerivativeImage || resolved.codexClipboardImage) &&
		!strings.HasPrefix(contentType, "image/") {
		writeError(w, http.StatusBadRequest, "仅支持图片预览")
		return
	}
	writeFileReadResult(w, req, realPath, contentType, data)
}

var errFilePathOutsideScope = errors.New("file path outside scope")
var evalFileSymlinks = filepath.EvalSymlinks

func (r *Router) resolveReadableFilePath(raw string) (fileReadResolvedPath, error) {
	if scope, ok := r.browserPathScope(raw); ok {
		return fileReadResolvedPath{realPath: scope.realPath}, nil
	}
	// gateway resolver 使用 EvalSymlinks 验证边界。目标缺失或被 macOS 拒绝时，
	// 仍需在既有授权根内保留原始错误，避免把 ENOENT/EPERM 误报为越界。
	if r.filePathLexicallyInScope(raw) {
		abs, err := filepath.Abs(raw)
		if err != nil {
			return fileReadResolvedPath{}, errFilePathOutsideScope
		}
		if _, err := evalFileSymlinks(abs); err != nil {
			return fileReadResolvedPath{}, err
		}
		// 能成功解析却未通过 gateway 的路径可能经符号链接逃逸，必须继续拒绝。
		return fileReadResolvedPath{}, errFilePathOutsideScope
	}
	// 下方特定来源的兼容逻辑可能清理空白。精确路径未命中时，不能尝试读取另一个文件。
	if strings.TrimSpace(raw) != raw {
		return fileReadResolvedPath{}, errFilePathOutsideScope
	}
	// iPad 只能拿到 Mac 上的文件路径，无法直接访问 Photos Library。
	// 这里额外放行系统照片库的 derivatives 图片，保持预览可用，同时避免扩大成任意路径读取。
	if resolved, candidate, err := resolveAllowedPhotosDerivativeImagePath(raw); candidate {
		if err != nil {
			return fileReadResolvedPath{}, err
		}
		if resolved.realPath == "" {
			return fileReadResolvedPath{}, errFilePathOutsideScope
		}
		return resolved, nil
	}
	// Codex 桌面端把剪贴板图片写到当前 macOS 用户的临时目录，再在会话里保存 localImage 路径。
	// 只放行严格命名且可验证为图片的普通文件，不能把整个 /var/folders 暴露成 browse root。
	if runtime.GOOS == "darwin" {
		if resolved, ok := allowedCodexClipboardImagePath(raw, os.TempDir()); ok {
			return resolved, nil
		}
		// XcodeBuildMCP 模拟器截图同样落在该临时目录。只认临时目录直属、严格命名、当前用户
		// 创建的普通图片；已被系统清理的截图保留 ENOENT，客户端会显示“文件已不存在”。
		if screenshot, candidate, err := resolveXcodeBuildMCPScreenshotPath(raw, os.TempDir()); candidate {
			if err != nil {
				return fileReadResolvedPath{}, err
			}
			return fileReadResolvedPath{
				realPath:            screenshot.realPath,
				requiredContentType: screenshot.contentType,
				maxBytes:            xcodeBuildMCPScreenshotMaxBytes,
				verifiedFile:        screenshot.info,
				trustedRoot:         filepath.Dir(screenshot.realPath),
			}, nil
		}
	}
	// AI 在已授权会话里提到、写在系统临时目录的文件按精确路径放行；临时目录本身仍不授权。
	if resolved, candidate, err := r.resolveSessionReferencedTemporaryFile(raw); candidate {
		if err != nil {
			return fileReadResolvedPath{}, err
		}
		return resolved, nil
	}
	return fileReadResolvedPath{}, errFilePathOutsideScope
}

// filePathLexicallyInScope 只用于给读取失败分类，不授予任何访问。目标缺失或被 macOS
// 拒绝时 gateway resolver 无法 EvalSymlinks，这里用"原始绝对路径"和"最近可解析祖先
// canonical 化后的路径"两种写法，与 gateway 相同的三类授权根比较：项目、托管 worktree、
// browse root（含其 canonical 目标，覆盖符号链接形式配置的根）。
func (r *Router) filePathLexicallyInScope(raw string) bool {
	abs, err := filepath.Abs(raw)
	if err != nil {
		return false
	}
	candidates := []string{filepath.Clean(abs)}
	if canonical, ok := canonicalizeExistingPathPrefix(abs); ok && canonical != candidates[0] {
		candidates = append(candidates, canonical)
	}
	for _, candidate := range candidates {
		if r.projects != nil {
			for _, project := range r.projects.List() {
				projectAbs, _ := filepath.Abs(project.Path)
				if realPathWithin(project.RealPath, candidate) || realPathWithin(projectAbs, candidate) {
					return true
				}
			}
		}
		// 只读查找，不推进 LastUsedAt、不登记 pending use、不触发并发旧记录迁移写盘：分类错误不是一次真实访问。
		if r.hasManagedWorktreeForLexicalPath(candidate) {
			return true
		}
		for _, root := range r.cfg.BrowseRoots {
			rootAbs, err := filepath.Abs(strings.TrimSpace(root))
			if err != nil {
				continue
			}
			if realPathWithin(rootAbs, candidate) {
				return true
			}
			if realRoot, err := filepath.EvalSymlinks(rootAbs); err == nil && realPathWithin(realRoot, candidate) {
				return true
			}
		}
	}
	return false
}

// canonicalizeExistingPathPrefix 解析路径中最近一个存在的祖先，再拼回尚不存在的后缀。
// 文件已删除时，这让 "/link-root/sub/missing.md" 能与 gateway 使用的 canonical 根比较。
func canonicalizeExistingPathPrefix(abs string) (string, bool) {
	current := filepath.Clean(abs)
	suffix := []string{}
	for {
		if realPath, err := filepath.EvalSymlinks(current); err == nil {
			parts := []string{realPath}
			for index := len(suffix) - 1; index >= 0; index-- {
				parts = append(parts, suffix[index])
			}
			return filepath.Join(parts...), true
		}
		parent := filepath.Dir(current)
		if parent == current {
			return "", false
		}
		suffix = append(suffix, filepath.Base(current))
		current = parent
	}
}

func (r *Router) writeFileReadError(w http.ResponseWriter, path string, err error) {
	response := fileReadErrorResponse{Error: "路径不在允许范围内或不可访问", Code: fileReadCodePathOutsideScope}
	status := http.StatusForbidden
	switch {
	case errors.Is(err, fs.ErrNotExist):
		// 旧版 iOS 把 404/405 解释为“agentd 不支持文件预览”。继续返回 403，
		// 新版客户端通过稳定 code 区分文件缺失，旧版则保留原有通用提示。
		response.Error = "文件不存在"
		response.Code = fileReadCodeNotFound
	case errors.Is(err, fs.ErrPermission):
		response.Code = fileReadCodeAccessDenied
		domain := ""
		if r.doctor != nil && isMacOSTCCPermissionCandidate(err) {
			triggered := false
			domain, triggered = r.doctor.RequestFileAccess(path)
			if domain != "" {
				response.PermissionDomain = domain
			}
			if triggered {
				response.Action = "allow_on_mac"
			}
		}
		response.Error = fileAccessDeniedMessage(domain)
	case errors.Is(err, errFilePathOutsideScope):
	default:
		status = http.StatusInternalServerError
		response.Error = "读取文件失败"
		response.Code = fileReadCodeReadFailed
	}
	writeJSON(w, status, response)
}

// EACCES 是普通 POSIX 权限，不会触发 macOS 文件夹授权；只有 EPERM 才可能来自 TCC。
func isMacOSTCCPermissionCandidate(err error) bool {
	return runtime.GOOS == "darwin" && errors.Is(err, syscall.EPERM)
}

// fileAccessDeniedMessage 按权限域给出可执行提示。App 安装版由 Mimi Remote Mac supervisor
// 托管，隐私授权主体是主 App：照片图库在 App 设置里申请，文件夹权限也记在 App 名下。
// Homebrew / 开发版的主体仍是 agentd，照片图库不属于“文件与文件夹”，只能靠完全磁盘访问放行。
func fileAccessDeniedMessage(domain string) string {
	if runtime.GOOS != "darwin" {
		return "agentd 无法访问该路径：操作系统拒绝了读取权限。请检查 agentd 运行用户对该路径及其父目录的读取权限，并重启服务后重试。"
	}
	ownedByApp := doctor.FileAccessPermissionsOwnedByMacApp()
	if domain == "photos_library" {
		if ownedByApp {
			return "agentd 无法访问照片图库：它与“图片”文件夹使用不同的权限。请在 Mac 上打开 Mimi Remote Mac 的 设置 → 文件访问，点“允许访问照片”；之前拒绝过时点“打开照片隐私设置”开启 Mimi Remote Mac，然后重试。"
		}
		return "agentd 无法访问照片图库：它与“图片”文件夹使用不同的权限。请在 Mac 的 系统设置 → 隐私与安全性 → 完全磁盘访问 中添加 /opt/homebrew/opt/mimi-remote/bin/agentd，然后重试。"
	}
	owner := "agentd"
	if ownedByApp {
		owner = "Mimi Remote Mac"
	}
	labels := map[string]string{
		"desktop":   "桌面",
		"documents": "文稿",
		"downloads": "下载",
	}
	if label, ok := labels[domain]; ok {
		return "agentd 无法访问“" + label + "”文件夹。请在 Mac 上允许系统弹出的访问提示；如果没有提示或之前拒绝过，请在 系统设置 → 隐私与安全性 → 文件与文件夹 或 完全磁盘访问 中为 " + owner + " 开启，然后重试。"
	}
	return "agentd 无法读取该文件。请检查该文件及父目录的读取权限后重试。"
}

// allowedCodexClipboardImagePath 返回可读取的剪贴板图片，并记录解析时校验过的文件身份；
// 处理器只能经 fd 读取这个同一文件，见 readVerifiedPreviewFile。
func allowedCodexClipboardImagePath(raw string, temporaryRoot string) (fileReadResolvedPath, bool) {
	path := strings.TrimSpace(raw)
	root := strings.TrimSpace(temporaryRoot)
	if path == "" || root == "" || !isCodexClipboardImageName(filepath.Base(path)) {
		return fileReadResolvedPath{}, false
	}

	abs, err := filepath.Abs(path)
	if err != nil {
		return fileReadResolvedPath{}, false
	}
	// 最终文件本身不允许是符号链接、硬链接或他人创建的文件；否则可信文件名可以借道指向任意内容。
	info, err := os.Lstat(abs)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() ||
		!fileOwnedByCurrentUserWithSingleLink(info) {
		return fileReadResolvedPath{}, false
	}
	realPath, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return fileReadResolvedPath{}, false
	}
	realRoot, err := filepath.EvalSymlinks(root)
	if err != nil {
		realRoot, err = filepath.Abs(root)
		if err != nil {
			return fileReadResolvedPath{}, false
		}
	}
	if filepath.Clean(filepath.Dir(realPath)) != filepath.Clean(realRoot) ||
		!isCodexClipboardImageName(filepath.Base(realPath)) {
		return fileReadResolvedPath{}, false
	}
	return fileReadResolvedPath{
		realPath:            realPath,
		codexClipboardImage: true,
		verifiedFile:        info,
		trustedRoot:         realRoot,
	}, true
}

func isCodexClipboardImageName(name string) bool {
	const prefix = "codex-clipboard-"
	ext := strings.ToLower(filepath.Ext(name))
	if _, ok := codexClipboardImageExtensions[ext]; !ok {
		return false
	}
	stem := strings.TrimSuffix(name, filepath.Ext(name))
	if !strings.HasPrefix(stem, prefix) {
		return false
	}
	id := strings.TrimPrefix(stem, prefix)
	if len(id) != 36 || id[8] != '-' || id[13] != '-' || id[18] != '-' || id[23] != '-' {
		return false
	}
	for index, value := range id {
		if index == 8 || index == 13 || index == 18 || index == 23 {
			continue
		}
		if !((value >= '0' && value <= '9') || (value >= 'a' && value <= 'f') || (value >= 'A' && value <= 'F')) {
			return false
		}
	}
	return true
}

// resolveAllowedPhotosDerivativeImagePath 返回 (resolved, candidate, err)。candidate 表示
// 路径在结构上属于 Pictures 下某个 .photoslibrary 的 derivatives；此时解析失败要保留
// ENOENT/EPERM，让调用方区分“照片图库被 macOS 拒绝”和“越界”。resolved.realPath 为空表示
// 解析到了授权范围外；非空时同时记录解析时的文件身份，处理器只能经 fd 读取这个同一文件。
func resolveAllowedPhotosDerivativeImagePath(raw string) (fileReadResolvedPath, bool, error) {
	path := strings.TrimSpace(raw)
	if path == "" {
		return fileReadResolvedPath{}, false, nil
	}
	if _, ok := filePreviewImageExtensions[strings.ToLower(filepath.Ext(path))]; !ok {
		return fileReadResolvedPath{}, false, nil
	}

	abs, err := filepath.Abs(path)
	if err != nil {
		return fileReadResolvedPath{}, false, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return fileReadResolvedPath{}, false, nil
	}
	picturesRoot := filepath.Join(home, "Pictures")
	if !realPathWithin(picturesRoot, abs) || !photosDerivativePathStructure(abs) {
		return fileReadResolvedPath{}, false, nil
	}

	realPath, err := evalFileSymlinks(abs)
	if err != nil {
		return fileReadResolvedPath{}, true, err
	}
	realPicturesRoot, err := evalFileSymlinks(picturesRoot)
	if err != nil {
		realPicturesRoot, err = filepath.Abs(picturesRoot)
		if err != nil {
			return fileReadResolvedPath{}, true, err
		}
	}
	if !realPathWithin(realPicturesRoot, realPath) || !photosDerivativePathStructure(realPath) {
		return fileReadResolvedPath{}, true, nil
	}
	// 这里的 Lstat 与上面的 EvalSymlinks 之间仍可能有上级目录被换成符号链接，所以记录的身份
	// 只作辅助；真正的边界由读取阶段从 realPicturesRoot 逐级 O_NOFOLLOW 打开 realPath 保证。
	// 照片图库内部是否使用硬链接没有可靠依据，因此放宽 owner/单链接要求；同一卷上预先放进
	// derivatives、指向图库外 inode 的硬链接不在防护范围内。
	info, err := os.Lstat(realPath)
	if err != nil {
		return fileReadResolvedPath{}, true, err
	}
	return fileReadResolvedPath{
		realPath:               realPath,
		photosDerivativeImage:  true,
		verifiedFile:           info,
		trustedRoot:            realPicturesRoot,
		relaxOwnerAndLinkCheck: true,
	}, true, nil
}

func photosDerivativePathStructure(path string) bool {
	parts := strings.Split(filepath.ToSlash(path), "/")
	for idx, part := range parts {
		if !strings.HasSuffix(strings.ToLower(part), ".photoslibrary") {
			continue
		}
		if idx+2 < len(parts) &&
			strings.EqualFold(parts[idx+1], "resources") &&
			strings.EqualFold(parts[idx+2], "derivatives") {
			return true
		}
	}
	return false
}

func detectFileContentType(path string, data []byte) string {
	if value := mime.TypeByExtension(strings.ToLower(filepath.Ext(path))); value != "" {
		return value
	}
	return detectFileContentTypeFromBytes(data)
}

func detectFileContentTypeFromBytes(data []byte) string {
	if len(data) == 0 {
		return "application/octet-stream"
	}
	sample := data
	if len(sample) > 512 {
		sample = sample[:512]
	}
	return http.DetectContentType(sample)
}
