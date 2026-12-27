package driftwatch

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log/slog"
	"sort"
	"strings"
)

type FieldSignature struct {
	PathHash string `json:"path_hash"`
	PathHint string `json:"path_hint,omitempty"`
	Type     string `json:"type"`
	Nullable bool   `json:"nullable"`
}

type DriftReport struct {
	BreakingRemovals []string `json:"breaking_removals"`
	TypeMismatches   []string `json:"type_mismatches"`
	AdditiveFields   []string `json:"additive_fields"`
	Severity         string   `json:"severity"`
}

type Service struct {
	logger                 *slog.Logger
	slackLinearAlertActive bool
}

func NewService(logger *slog.Logger, slackLinearAlertActive bool) *Service {
	return &Service{
		logger:                 logger,
		slackLinearAlertActive: slackLinearAlertActive,
	}
}

// ComputeFingerprint extracts hashed JSON field-path signatures from a raw payload.
// In production, customer VPC chalkline sidecars run this same walk locally so raw PII never leaves.
func ComputeFingerprint(rawJSON []byte) ([]FieldSignature, string, error) {
	var doc any
	if err := json.Unmarshal(rawJSON, &doc); err != nil {
		return nil, "", fmt.Errorf("unmarshal payload: %w", err)
	}
	seen := make(map[string]FieldSignature)
	walkValue("$", doc, seen)

	sigs := make([]FieldSignature, 0, len(seen))
	for _, s := range seen {
		sigs = append(sigs, s)
	}
	sort.Slice(sigs, func(i, j int) bool { return sigs[i].PathHash < sigs[j].PathHash })

	canonicalBytes, _ := json.Marshal(sigs)
	sum := sha256.Sum256(canonicalBytes)
	return sigs, hex.EncodeToString(sum[:]), nil
}

func walkValue(prefix string, v any, out map[string]FieldSignature) {
	switch val := v.(type) {
	case map[string]any:
		for k, child := range val {
			walkValue(prefix+"."+k, child, out)
		}
	case []any:
		if len(val) == 0 {
			recordField(prefix+"[]", "array_empty", false, out)
			return
		}
		walkValue(prefix+"[]", val[0], out)
	case nil:
		recordField(prefix, "null", true, out)
	case string:
		recordField(prefix, "string", false, out)
	case float64:
		recordField(prefix, "number", false, out)
	case bool:
		recordField(prefix, "boolean", false, out)
	}
}

func recordField(path, ftype string, nullable bool, out map[string]FieldSignature) {
	h := sha256.Sum256([]byte(path))
	ph := hex.EncodeToString(h[:12])
	if prev, ok := out[ph]; ok {
		if ftype == "null" {
			prev.Nullable = true
			out[ph] = prev
		}
		return
	}
	out[ph] = FieldSignature{PathHash: ph, PathHint: redactHint(path), Type: ftype, Nullable: nullable}
}

func redactHint(path string) string {
	parts := strings.Split(path, ".")
	if len(parts) <= 2 {
		return path
	}
	return parts[0] + ".*." + parts[len(parts)-1]
}

// DiffSchemas compares a registered event_schemas baseline against an observed chalkline batch.
func (s *Service) DiffSchemas(baseline, observed []FieldSignature, strict bool) DriftReport {
	baseMap := make(map[string]FieldSignature, len(baseline))
	for _, b := range baseline {
		baseMap[b.PathHash] = b
	}
	obsMap := make(map[string]FieldSignature, len(observed))
	for _, o := range observed {
		obsMap[o.PathHash] = o
	}

	var rep DriftReport
	for hash, b := range baseMap {
		o, ok := obsMap[hash]
		if !ok {
			rep.BreakingRemovals = append(rep.BreakingRemovals, hash)
			continue
		}
		if b.Type != o.Type && !(b.Nullable && o.Type == "null") {
			rep.TypeMismatches = append(rep.TypeMismatches, fmt.Sprintf("%s:%s->%s", hash, b.Type, o.Type))
		}
	}
	for hash := range obsMap {
		if _, ok := baseMap[hash]; !ok {
			rep.AdditiveFields = append(rep.AdditiveFields, hash)
		}
	}

	switch {
	case len(rep.BreakingRemovals) > 0 || len(rep.TypeMismatches) > 0:
		rep.Severity = "critical"
	case len(rep.AdditiveFields) > 0 && strict:
		rep.Severity = "warn"
	default:
		rep.Severity = "info"
	}
	return rep
}

// DispatchBreakingDriftAlert notifies Slack/Linear when a PR removes a field still consumed by enterprise tenants.
func (s *Service) DispatchBreakingDriftAlert(_ context.Context, orgSlug, eventVersion string, rep DriftReport) error {
	if !s.slackLinearAlertActive || rep.Severity != "critical" {
		return nil
	}
	// TODO(driftwatch): wire Linear GraphQL issue creation & Slack BlockKit webhook once OAuth app review clears.
	s.logger.Info("driftwatch PR alert stub triggered",
		"org", orgSlug,
		"version", eventVersion,
		"removals", len(rep.BreakingRemovals),
	)
	return nil
}
