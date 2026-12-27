package backoffsim

import (
	"fmt"
	"math"
	"math/rand"
	"strings"
	"time"
)

type JitterMode string

const (
	JitterNone JitterMode = "none"
	JitterFull JitterMode = "full"
	JitterEqual JitterMode = "equal"
)

type RetryPolicy struct {
	InitialBackoff time.Duration `json:"initial_backoff"`
	MaxBackoff     time.Duration `json:"max_backoff"`
	MaxAttempts    int           `json:"max_attempts"`
	Multiplier     float64       `json:"multiplier"`
	Jitter         JitterMode    `json:"jitter"`
	ConcurrencyCap int           `json:"concurrency_cap"`
}

type SimBucket struct {
	MinuteOffset int `json:"minute_offset"`
	Attempts     int `json:"attempts"`
}

type SimResult struct {
	PeakAttemptsPerMin int         `json:"peak_attempts_per_min"`
	TotalRetries       int         `json:"total_retries"`
	ExhaustedEvents    int         `json:"exhausted_events"`
	Timeline           []SimBucket `json:"timeline"`
}

type Simulator struct{}

func NewSimulator() *Simulator {
	return &Simulator{}
}

// SimulateRetryStorm models thundering-herd retry amplification when a tenant endpoint returns 5xx.
func (s *Simulator) SimulateRetryStorm(initialFailures int, outageMinutes int, policy RetryPolicy, seed int64) SimResult {
	if policy.MaxAttempts <= 0 {
		policy.MaxAttempts = 5
	}
	if policy.Multiplier <= 1.0 {
		policy.Multiplier = 2.0
	}
	if policy.InitialBackoff <= 0 {
		policy.InitialBackoff = 5 * time.Second
	}
	if policy.MaxBackoff <= 0 {
		policy.MaxBackoff = 15 * time.Minute
	}

	rng := rand.New(rand.NewSource(seed))
	minuteCounts := make(map[int]int)
	outageEnd := time.Duration(outageMinutes) * time.Minute

	var res SimResult
	for i := 0; i < initialFailures; i++ {
		// Spread initial failures across the first minute of the outage.
		elapsed := time.Duration(rng.Intn(60)) * time.Second
		recovered := false

		for attempt := 1; attempt <= policy.MaxAttempts; attempt++ {
			delay := computeDelay(policy, attempt, rng)
			elapsed += delay
			minIdx := int(elapsed / time.Minute)
			minuteCounts[minIdx]++
			res.TotalRetries++

			if elapsed >= outageEnd {
				recovered = true
				break
			}
		}
		if !recovered {
			res.ExhaustedEvents++
		}
	}

	maxMin := outageMinutes + 20
	for m := 0; m <= maxMin; m++ {
		c := minuteCounts[m]
		if policy.ConcurrencyCap > 0 && c > policy.ConcurrencyCap*60 {
			c = policy.ConcurrencyCap * 60
		}
		if c > res.PeakAttemptsPerMin {
			res.PeakAttemptsPerMin = c
		}
		if c > 0 {
			res.Timeline = append(res.Timeline, SimBucket{MinuteOffset: m, Attempts: c})
		}
	}
	return res
}

func computeDelay(p RetryPolicy, attempt int, rng *rand.Rand) time.Duration {
	raw := float64(p.InitialBackoff) * math.Pow(p.Multiplier, float64(attempt-1))
	if raw > float64(p.MaxBackoff) {
		raw = float64(p.MaxBackoff)
	}
	switch p.Jitter {
	case JitterFull:
		return time.Duration(rng.Float64() * raw)
	case JitterEqual:
		half := raw / 2
		return time.Duration(half + rng.Float64()*half)
	default:
		return time.Duration(raw)
	}
}

// ExportCurlFixture generates a minimal reproducible shell script for local retry-storm testing.
func (s *Simulator) ExportCurlFixture(targetURL string, policy RetryPolicy) string {
	// TODO(backoff_sim): emit full table-driven Go test with httptest.NewServer once UI export modal lands.
	var b strings.Builder
	b.WriteString("#!/usr/bin/env bash\nset -euo pipefail\n")
	b.WriteString(fmt.Sprintf("# Battenbox backoff_sim fixture (jitter=%s, max_attempts=%d)\n", policy.Jitter, policy.MaxAttempts))
	b.WriteString(fmt.Sprintf("curl -sS -o /dev/null -w '%%{http_code}\n' -X POST %q -H 'Content-Type: application/json' -d '{\"battenbox_sim\":true}'\n", targetURL))
	return b.String()
}
