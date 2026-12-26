package appserver

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"reflect"
	"testing"
	"testing/synctest"
)

// 同一个 id 可以同时出现在正向调用的响应和反向审批中。仅前者能结束在途调用。
func FuzzClientJSONRPCFrame(f *testing.F) {
	for _, line := range []string{
		`{"id":1,"result":{"ok":true}}`,
		`{"id":"1","error":{"code":-32001,"message":"busy"}}`,
		`{"id":9007199254740993,"result":null}`,
		`{"id":1,"method":"execCommandApproval","params":{"callId":"c"}}`,
		`{"method":"turn/completed","params":{"turnId":"t"}}`,
		`{"id":null,"method":"serverRequest/resolved","params":{"requestId":1}}`,
		`{"id":1,"error":{"code":"invalid"}}`,
		`{"id":1,"result":{}}{"id":2}`,
		`{"id":1,`,
		`{}`,
		"",
	} {
		f.Add([]byte(line))
	}
	f.Fuzz(func(t *testing.T, line []byte) {
		if len(line) > 16<<10 {
			return
		}
		synctest.Test(t, func(t *testing.T) {
			var requests []ServerRequest
			client := NewClient(nil, io.Discard, ClientOptions{
				ServerRequestHandler: func(_ context.Context, req ServerRequest) (any, *RPCError) {
					requests = append(requests, req)
					return nil, nil
				},
			})
			defer client.Close()
			responses := make(chan rpcResponse, 2)
			client.pending[newRequestID(1)] = responses
			err := client.handleLine(line)
			synctest.Wait()

			var frame wireMessage
			raw := bytes.TrimSpace(line)
			empty := len(raw) == 0
			invalid := !empty && (json.Unmarshal(raw, &frame) != nil || frame.ID == nil && frame.Method == "")
			if (err != nil) != invalid {
				t.Fatalf("invalid=%t, parser error=%v", invalid, err)
			}

			// 独立核对三个输出，坏帧、空行和不匹配的响应都不能触发分发。
			wantRequests, wantNotifications := 0, 0
			want := rpcResponse{result: json.RawMessage(`"follow-up"`)}
			switch {
			case invalid || empty:
			case frame.ID == nil:
				wantNotifications = 1
			case frame.Method != "":
				wantRequests = 1
			default:
				// appserver.Client 兼容回显为字符串的调用 ID。
				var id string
				if string(*frame.ID) == "1" || (json.Unmarshal(*frame.ID, &id) == nil && id == "1") {
					want = rpcResponse{result: frame.Result, err: frame.Error}
				}
			}
			if len(requests) != wantRequests || (wantRequests == 1 && !bytes.Equal(requests[0].ID, *frame.ID)) {
				t.Fatal("incorrect reverse request delivery")
			}
			if len(client.notifications) != wantNotifications {
				t.Fatal("incorrect notification delivery")
			}

			// 同 id 的后续响应只能补齐未完成的调用，不能覆盖或重复投递首个结果。
			if err := client.handleLine([]byte(`{"id":1,"result":"follow-up"}`)); err != nil {
				t.Fatal(err)
			}
			if len(responses) != 1 || client.Diagnostics().PendingRequests != 0 {
				t.Fatal("request did not complete exactly once")
			}
			if got := <-responses; !reflect.DeepEqual(got, want) {
				t.Fatal("wrong frame completed the request")
			}
		})
	})
}
