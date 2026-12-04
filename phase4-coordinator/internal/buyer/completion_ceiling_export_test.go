package buyer

// NonStreamCompletionCeilingForTest is the ceiling of a response body without
// an authenticated output limit.
func NonStreamCompletionCeilingForTest(body []byte) int64 {
	return *reportedCompletionCeiling(nil, generatedText(body, false))
}
