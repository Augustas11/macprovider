package trustpool

import (
	"testing"
)

// FuzzGoldenTrustPoolsValidation fuzzes trust pool ID validation with path
// traversal, SQL/header injection, and boundary lengths while proving valid
// canonical pool IDs still pass.
func FuzzGoldenTrustPoolsValidation(f *testing.F) {
	f.Add("X6wTI3qqoDo81eZKsLjRJQ")
	f.Add("../../../admin/pools")
	f.Add("pool' OR '1'='1")
	f.Add("pool\r\nX-Evil: 1")
	f.Add("")

	if err := ValidateCanonicalPoolID("X6wTI3qqoDo81eZKsLjRJQ"); err != nil {
		f.Fatalf("valid canonical pool_id rejected: %v", err)
	}
	if err := ValidatePoolID("../../../admin"); err == nil {
		f.Fatalf("path-traversal pool_id accepted")
	}

	f.Fuzz(func(t *testing.T, raw string) {
		_ = ValidatePoolID(raw)
		_ = ValidateCanonicalPoolID(raw)
	})
}
