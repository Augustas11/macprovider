package buyer

// NonStreamCompletionCeilingForTest is the ceiling of a response body without
// an authenticated output limit.
func NonStreamCompletionCeilingForTest(body []byte) int64 {
	return *reportedCompletionCeiling(nil, generatedText(body, false))
}

// TextCompletionCeilingForTest is the ceiling of delivered text, without an
// authenticated output limit.
func TextCompletionCeilingForTest(text string) int64 {
	return *reportedCompletionCeiling(nil, text)
}

// ToolCallMarkupForTest is the per-call markup a tool call's ceiling text
// carries ahead of its name and arguments.
var ToolCallMarkupForTest = toolCallMarkup
