package config

import (
	"encoding/json"
	"testing"
)

func TestApprovalBrokerPreservesExplicitOptOut(t *testing.T) {
	for _, raw := range []string{"{}", `{"approval_broker":true}`, `{"approval_broker":false}`} {
		var app AppServerConfig
		if err := json.Unmarshal([]byte(raw), &app); err != nil {
			t.Fatal(err)
		}
		data, err := json.Marshal(app)
		if err != nil {
			t.Fatal(err)
		}
		var restored AppServerConfig
		if err := json.Unmarshal(data, &restored); err != nil {
			t.Fatal(err)
		}
		if raw == "{}" {
			if restored.ApprovalBroker != nil {
				t.Fatal("missing flag must remain automatic")
			}
		} else if restored.ApprovalBroker == nil || *restored.ApprovalBroker != (raw == `{"approval_broker":true}`) {
			t.Fatal("config round trip lost explicit broker policy")
		}
	}
}
