package claudebridge

import "github.com/google/uuid"

// ValidHandoffUUID 只接受带连字符的 UUID。uuid.Parse 本身也接受紧凑形式、URN 和大括号。
func ValidHandoffUUID(value string) bool {
	if len(value) != 36 {
		return false
	}
	id, err := uuid.Parse(value)
	return err == nil && id != uuid.Nil
}
