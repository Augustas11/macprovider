package buyer

import "testing"

func TestChatResponseWithReportedTokenCounts(t *testing.T) {
	prompt, completion := int64(2000), int64(1000)
	const counts = `"completion_tokens":1000,"prompt_tokens":2000,"total_tokens":3000`
	for _, tc := range []struct{ name, body, want string }{
		{
			"understated", `{"id":"c","usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2,"zz_other":7}}`,
			`{"id":"c","usage":{` + counts + `,"zz_other":7}}`,
		},
		{"incomplete", `{"usage":{"prompt_tokens":null}}`, `{"usage":{` + counts + `}}`},
		{"usage under another spelling", `{"Usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2}}`, `{"usage":{` + counts + `}}`},
		{"long s in usage", `{"usage":{` + counts + `},"u\u017fage":{"prompt_tokens":1}}`, `{"usage":{` + counts + `}}`},
		{"count under another spelling", `{"usage":{` + counts + `,"prompt_to\u212aens":1}}`, `{"usage":{` + counts + `}}`},
		{"matching stays byte-identical", `{ "usage": {` + counts + `} }`, `{ "usage": {` + counts + `} }`},
		{"no usage", `{"id":"c"}`, `{"id":"c"}`},
		{"null usage", `{"usage":null}`, `{"usage":null}`},
	} {
		if got := string(chatResponseWithReportedTokenCounts([]byte(tc.body), &prompt, &completion)); got != tc.want {
			t.Errorf("%s: got %s, want %s", tc.name, got, tc.want)
		}
	}
}
