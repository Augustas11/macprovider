package relayblind

import (
	"crypto/x509"
	"errors"
	"fmt"
	"time"
)

// VerifyPrivacyReservation runs the SPEC-049-R016 buyer checks on a privacy
// reservation, before anything is encrypted to the provider it names. Only
// tests set appAttestRoot; nil means Apple's root.
func VerifyPrivacyReservation(reservation ReservationResponse, pin IdentityPin, expectedSEFingerprint, assurance string, approvedCDHashes *ApprovedCDHashList, expectedTeamID string, appAttestRoot *x509.Certificate, now time.Time) error {
	if reservation.Version != PrivacyReservationVersion {
		return errors.New("privacy class reservation rejected")
	}
	attestation := reservation.PrivacyKeyAttestation
	if reservation.PrivacyClass != PrivacyClassV1 || reservation.PrivacyAssurance != assurance || attestation == nil || attestation.Assurance != PrivacyAssurance {
		return errors.New("privacy assurance rejected")
	}
	if err := attestation.Verify(pin, reservation.PrivacyKeyAttestationSignature, reservation.KeyRecord); err != nil {
		return fmt.Errorf("privacy key attestation rejected: %w", err)
	}
	if approvedCDHashes != nil && !approvedCDHashes.ContainsCDHash(attestation.CodeCDHash, attestation.BinaryVersion) {
		return errors.New("privacy code_cdhash rejected: not in offline-signed approved cdhash list")
	}
	if reservation.PrivacyAppAttestBundle != nil {
		if err := VerifyPrivacyAppAttestBundle(*reservation.PrivacyAppAttestBundle, BuyerAppAttestVerifyInput{
			ExpectedIdentityPublicKey:      pin.IdentityPublicKey,
			ExpectedSEPublicKeyFingerprint: expectedSEFingerprint,
			ExpectedKeyRecordDigest:        reservation.KeyRecordDigest,
			ExpectedCodeCDHash:             attestation.CodeCDHash,
			ExpectedBinaryVersion:          attestation.BinaryVersion,
			ExpectedTeamID:                 expectedTeamID,
			ApprovedCDHashes:               approvedCDHashes,
			Root:                           appAttestRoot,
			Now:                            now,
		}); err != nil {
			return fmt.Errorf("privacy app attest bundle rejected: %w", err)
		}
	} else if assurance == PrivacyAssuranceCodeBound || expectedTeamID != "" || appAttestRoot != nil {
		return errors.New("privacy app attest bundle missing from reservation")
	}
	return nil
}
