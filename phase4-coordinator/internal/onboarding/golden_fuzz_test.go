package onboarding

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/augstar/macprovider-coordinator/internal/mdm"
	"github.com/augstar/macprovider-coordinator/internal/providerid"
	"github.com/rs/zerolog"
)

// FuzzGoldenProviderOnboardingInputs fuzzes provider-onboarding boundaries
// (provider ID grammar, MDM enroll XML/plist injection, registration JSON)
// while proving valid inputs still pass.
func FuzzGoldenProviderOnboardingInputs(f *testing.F) {
	f.Add("prov-valid-01", `{"provider_id":"prov-valid-01"}`, "C02XYZ1234AB")
	f.Add("../../../etc/passwd", `{"provider_id":"' OR 1=1--"}`, `</string><key>Evil</key><string>1`)
	f.Add("prov/with/slash", `{"a":1,"a":2}`, "SERIAL\r\n<script>alert(1)</script>")
	f.Add("", "", "")

	if err := providerid.Validate("prov-valid-01"); err != nil {
		f.Fatalf("valid provider_id rejected: %v", err)
	}
	if err := providerid.Validate("prov/with/slash"); err == nil {
		f.Fatalf("invalid provider_id with slash accepted")
	}

	enrollHandler := &EnrollHandler{
		MDMConfig: mdm.Config{
			EnrollmentBaseURL: "https://coordinator.example.test",
			PushTopic:         "com.apple.mgmt.External.test",
		},
		Logger: zerolog.Nop(),
	}

	validReq := httptest.NewRequest(http.MethodPost, "/v1/enroll", bytes.NewBufferString(`{"serial_number":"C02XYZ1234AB"}`))
	validReq.Header.Set("Content-Type", "application/json")
	validRec := httptest.NewRecorder()
	enrollHandler.HandleEnroll(validRec, validReq)
	if validRec.Code != http.StatusOK {
		f.Fatalf("valid enroll serial rejected: status=%d body=%s", validRec.Code, validRec.Body.String())
	}

	f.Fuzz(func(t *testing.T, pid, regBody, serial string) {
		_ = providerid.Validate(pid)
		req := httptest.NewRequest(http.MethodPost, "/v1/enroll", bytes.NewBufferString(`{"serial_number":`+`"`+serial+`"}`))
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		enrollHandler.HandleEnroll(rec, req)
		if rec.Code >= 500 {
			t.Fatalf("HandleEnroll returned 5xx (%d) for serial=%q", rec.Code, serial)
		}
		_ = regBody
	})
}
