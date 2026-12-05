package buyer

// NonStreamCompletionCeilingForTest is the ceiling of a response body without
// an authenticated output limit.
func NonStreamCompletionCeilingForTest(body []byte) int64 {
	return *reportedCompletionCeiling(nil, generatedText(body, false))
}

// HeldSelectionCeilingForTest is the ceiling of a held tool-selection stream
// that delivered text, without an authenticated output limit.
func HeldSelectionCeilingForTest(text string) int64 {
	return *reportedCompletionCeilingWithAllowance(nil, text, heldReasoningAllowance)
}
