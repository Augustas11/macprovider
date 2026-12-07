package billing

import (
	"errors"
	"math/big"
	"regexp"
	"strconv"
	"strings"
)

var canonicalUSDCPattern = regexp.MustCompile(`^(\d+)(?:\.(\d{1,6}))?$`)

// FormatUSDC formats micro-USDC credit units (1 USDC = 1_000_000) as a 6-decimal
// string. Single canonical formatter across coordinator packages (ADR-002).
func FormatUSDC(units int64) string {
	return new(big.Rat).SetFrac64(units, 1_000_000).FloatString(6)
}

// ParseUSDC parses a positive USDC decimal string (up to 6 decimal places) into
// micro-USDC credit units. Single canonical parser across coordinator packages (ADR-002).
func ParseUSDC(raw string) (int64, error) {
	s := strings.TrimSpace(raw)
	m := canonicalUSDCPattern.FindStringSubmatch(s)
	if m == nil {
		return 0, errors.New("amount must be a positive USDC decimal with at most 6 decimals")
	}
	units, err := strconv.ParseInt(m[1]+(m[2] + "000000")[:6], 10, 64)
	if err != nil || units <= 0 {
		return 0, errors.New("amount must be positive")
	}
	return units, nil
}
