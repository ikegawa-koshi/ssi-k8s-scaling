package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math/rand"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Connection struct {
	IVIndex      int    `json:"iv_index"`
	HolderDomain int    `json:"holder_domain"`
	IVURL        string `json:"iv_url"`
	IVConnID     string `json:"iv_connection_id"`
	CredDefID    string `json:"creddef_id"`
}

type StepResult struct {
	RateTarget int     `json:"rate_target"`
	RateActual float64 `json:"rate_actual"`
	OpsSent    int     `json:"ops_sent"`
	TStart     float64 `json:"t_start"`
	TEnd       float64 `json:"t_end"`
	Duration   float64 `json:"duration"`
}

type SendResult struct {
	Mode         string       `json:"mode"`
	SendElapsed  float64      `json:"send_elapsed_s"`
	TotalElapsed float64      `json:"total_elapsed_s"`
	TotalSent    int          `json:"total_sent"`
	SuccessSends int64        `json:"success_sends"`
	FailedSends  int64        `json:"failed_sends"`
	RateStart    int          `json:"rate_start,omitempty"`
	RateEnd      int          `json:"rate_end,omitempty"`
	RateStep     int          `json:"rate_step,omitempty"`
	StepDuration int          `json:"step_duration,omitempty"`
	Steps        []StepResult `json:"steps,omitempty"`
	RateTarget   int          `json:"rate_target,omitempty"`
	SendRate     float64      `json:"send_rate,omitempty"`
	Total        int          `json:"total,omitempty"`
	Errors       map[string]int `json:"errors"`
}

func buildVCBody(connID, credDefID string, numAttrs int) map[string]interface{} {
	attrs := make([]map[string]string, numAttrs)
	for i := 0; i < numAttrs; i++ {
		attrs[i] = map[string]string{
			"name":  fmt.Sprintf("attr_%d", i),
			"value": fmt.Sprintf("%08d", rand.Intn(100000000)),
		}
	}
	return map[string]interface{}{
		"auto_issue":  true,
		"auto_remove": true,
		"connection_id": connID,
		"filter": map[string]interface{}{
			"indy": map[string]string{"cred_def_id": credDefID},
		},
		"credential_preview": map[string]interface{}{
			"@type":      "issue-credential/2.0/credential-preview",
			"attributes": attrs,
		},
		"trace": true,
	}
}

func buildVPBody(connID, credDefID string, numAttrs int) map[string]interface{} {
	reqAttrs := make(map[string]interface{}, numAttrs)
	for i := 0; i < numAttrs; i++ {
		reqAttrs[fmt.Sprintf("attr_%d_ref", i)] = map[string]interface{}{
			"name":         fmt.Sprintf("attr_%d", i),
			"restrictions": []map[string]string{{"cred_def_id": credDefID}},
		}
	}
	return map[string]interface{}{
		"connection_id": connID,
		"presentation_request": map[string]interface{}{
			"indy": map[string]interface{}{
				"name":                 "perf",
				"version":              "1.0",
				"requested_attributes": reqAttrs,
				"requested_predicates": map[string]interface{}{},
			},
		},
		"auto_verify": true,
		"auto_remove": true,
	}
}

func main() {
	// Flags
	op := flag.String("op", "vc", "Operation: vc or vp")
	connFile := flag.String("connections", "", "Path to connections.json")
	ivCount := flag.Int("iv-count", 0, "Number of active IVs (first N)")
	ivIndices := flag.String("iv-indices", "", "Explicit IV indices (comma-separated)")
	numAttrs := flag.Int("num-attrs", 10, "Number of VC attributes")

	// Fixed-rate mode
	count := flag.Int("count", 0, "Number of ops (fixed-rate mode)")
	rate := flag.Int("rate", 0, "Target send rate req/s (fixed-rate mode)")

	// Ramp mode
	ramp := flag.Bool("ramp", false, "Enable ramp-up mode")
	rateStart := flag.Int("rate-start", 10, "Starting rate (ramp mode)")
	rateEnd := flag.Int("rate-end", 300, "Ending rate (ramp mode)")
	rateStep := flag.Int("rate-step", 25, "Rate increment per step (ramp mode)")
	stepDuration := flag.Int("step-duration", 10, "Seconds per rate step (ramp mode)")

	// Concurrency
	maxConcurrent := flag.Int("max-concurrent", 0, "Max concurrent requests (0=unlimited)")

	flag.Parse()

	if *connFile == "" {
		fmt.Fprintln(os.Stderr, "Error: --connections required")
		os.Exit(1)
	}
	if *op != "vc" && *op != "vp" {
		fmt.Fprintln(os.Stderr, "Error: --op must be vc or vp")
		os.Exit(1)
	}

	// Load connections
	data, err := os.ReadFile(*connFile)
	if err != nil {
		fmt.Fprintf(os.Stdout, "Error reading %s: %v\n", *connFile, err)
		os.Exit(1)
	}
	var allConns []Connection
	if err := json.Unmarshal(data, &allConns); err != nil {
		fmt.Fprintf(os.Stdout, "Error parsing connections: %v\n", err)
		os.Exit(1)
	}

	// Filter connections
	var conns []Connection
	if *ivIndices != "" {
		idxSet := make(map[int]bool)
		for _, s := range strings.Split(*ivIndices, ",") {
			if v, err := strconv.Atoi(strings.TrimSpace(s)); err == nil {
				idxSet[v] = true
			}
		}
		for _, c := range allConns {
			if idxSet[c.IVIndex] {
				conns = append(conns, c)
			}
		}
	} else if *ivCount > 0 {
		for _, c := range allConns {
			if c.IVIndex < *ivCount {
				conns = append(conns, c)
			}
		}
	} else {
		conns = allConns
	}

	if len(conns) == 0 {
		fmt.Fprintln(os.Stderr, "Error: no active connections")
		os.Exit(1)
	}

	// HTTP client with connection pooling
	transport := &http.Transport{
		MaxIdleConns:        1000,
		MaxIdleConnsPerHost: 100,
		MaxConnsPerHost:     0, // unlimited
		IdleConnTimeout:     120 * time.Second,
	}
	client := &http.Client{
		Transport: transport,
		Timeout:   120 * time.Second,
	}

	// Semaphore for concurrency limit
	var sem chan struct{}
	if *maxConcurrent > 0 {
		sem = make(chan struct{}, *maxConcurrent)
	}

	var successCount, failedCount int64
	errors := make(map[string]int)
	var errMu sync.Mutex

	fireOne := func(wg *sync.WaitGroup, idx int) {
		defer wg.Done()
		if sem != nil {
			sem <- struct{}{}
			defer func() { <-sem }()
		}

		conn := conns[idx%len(conns)]
		var body map[string]interface{}
		var apiPath string
		if *op == "vp" {
			body = buildVPBody(conn.IVConnID, conn.CredDefID, *numAttrs)
			apiPath = "present-proof-2.0/send-request"
		} else {
			body = buildVCBody(conn.IVConnID, conn.CredDefID, *numAttrs)
			apiPath = "issue-credential-2.0/send-offer"
		}
		bodyBytes, _ := json.Marshal(body)

		url := fmt.Sprintf("%s/%s", conn.IVURL, apiPath)
		resp, err := client.Post(url, "application/json", strings.NewReader(string(bodyBytes)))
		if err != nil {
			atomic.AddInt64(&failedCount, 1)
			errMu.Lock()
			key := fmt.Sprintf("%T", err)
			// Simplify error key
			if strings.Contains(key, "Timeout") || strings.Contains(err.Error(), "timeout") {
				key = "Timeout"
			} else if strings.Contains(err.Error(), "connection refused") {
				key = "ConnectionRefused"
			} else if strings.Contains(err.Error(), "EOF") {
				key = "EOF"
			}
			errors[key] = errors[key] + 1
			errMu.Unlock()
			return
		}
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()

		if resp.StatusCode >= 200 && resp.StatusCode < 300 {
			atomic.AddInt64(&successCount, 1)
		} else {
			atomic.AddInt64(&failedCount, 1)
			errMu.Lock()
			key := fmt.Sprintf("http_%d", resp.StatusCode)
			errors[key] = errors[key] + 1
			errMu.Unlock()
		}
	}

	if *ramp {
		// Ramp mode
		nSteps := (*rateEnd-*rateStart) / *rateStep + 1
		totalOps := 0
		for i := 0; i < nSteps; i++ {
			r := *rateStart + i*(*rateStep)
			totalOps += r * (*stepDuration)
		}
		fmt.Fprintf(os.Stdout, "Ramp: %s rate %d->%d step=%d dur=%ds (%d steps, ~%d ops, connections=%d)\n",
			strings.ToUpper(*op), *rateStart, *rateEnd, *rateStep, *stepDuration, nSteps, totalOps, len(conns))
		os.Stdout.Sync()

		globalStart := time.Now()
		var steps []StepResult
		idx := 0

		r := *rateStart
		for r <= *rateEnd {
			stepStart := time.Now()
			opsThisStep := r * (*stepDuration)
			interval := time.Duration(float64(time.Second) / float64(r))

			var wg sync.WaitGroup
			for i := 0; i < opsThisStep; i++ {
				wg.Add(1)
				go fireOne(&wg, idx)
				idx++
				time.Sleep(interval)
			}

			stepElapsed := time.Since(stepStart).Seconds()
			actualRate := float64(opsThisStep) / stepElapsed

			steps = append(steps, StepResult{
				RateTarget: r,
				RateActual: round2(actualRate),
				OpsSent:    opsThisStep,
				TStart:     round3(stepStart.Sub(globalStart).Seconds()),
				TEnd:       round3(time.Since(globalStart).Seconds()),
				Duration:   round3(stepElapsed),
			})

			fmt.Fprintf(os.Stdout, "  Step rate=%d: sent %d in %.1fs (actual=%.1f req/s, total=%d, ok=%d fail=%d)\n",
				r, opsThisStep, stepElapsed, actualRate, idx,
				atomic.LoadInt64(&successCount), atomic.LoadInt64(&failedCount))
			os.Stdout.Sync()

			r += *rateStep
		}

		sendElapsed := time.Since(globalStart).Seconds()

		// Wait for all in-flight requests
		fmt.Fprintf(os.Stdout, "  Waiting for in-flight requests...\n")
		// Give goroutines time to complete (they have 120s timeout)
		deadline := time.After(60 * time.Second)
		ticker := time.NewTicker(1 * time.Second)
		lastSuccess := atomic.LoadInt64(&successCount)
		stableCount := 0
		for {
			select {
			case <-deadline:
				goto done
			case <-ticker.C:
				cur := atomic.LoadInt64(&successCount) + atomic.LoadInt64(&failedCount)
				if cur == lastSuccess+atomic.LoadInt64(&failedCount) {
					// Check if all sent ops have responses
					if int(cur) >= idx {
						goto done
					}
					stableCount++
					if stableCount >= 5 {
						goto done
					}
				} else {
					stableCount = 0
					lastSuccess = atomic.LoadInt64(&successCount)
				}
			}
		}
	done:
		ticker.Stop()
		totalElapsed := time.Since(globalStart).Seconds()

		result := SendResult{
			Mode:         "ramp",
			SendElapsed:  round3(sendElapsed),
			TotalElapsed: round3(totalElapsed),
			TotalSent:    idx,
			SuccessSends: atomic.LoadInt64(&successCount),
			FailedSends:  atomic.LoadInt64(&failedCount),
			RateStart:    *rateStart,
			RateEnd:      *rateEnd,
			RateStep:     *rateStep,
			StepDuration: *stepDuration,
			Steps:        steps,
			Errors:       errors,
		}
		out, _ := json.Marshal(result)
		fmt.Println(string(out))

	} else {
		// Fixed-rate mode
		if *count <= 0 || *rate <= 0 {
			fmt.Fprintln(os.Stderr, "Error: --count and --rate required for fixed-rate mode")
			os.Exit(1)
		}
		fmt.Fprintf(os.Stdout, "Sending %d %s ops (rate=%d req/s, connections=%d)\n",
			*count, strings.ToUpper(*op), *rate, len(conns))

		interval := time.Duration(float64(time.Second) / float64(*rate))
		start := time.Now()
		var wg sync.WaitGroup

		for i := 0; i < *count; i++ {
			wg.Add(1)
			go fireOne(&wg, i)
			if i < *count-1 {
				time.Sleep(interval)
			}
		}

		sendElapsed := time.Since(start).Seconds()
		wg.Wait()
		totalElapsed := time.Since(start).Seconds()

		result := SendResult{
			Mode:         "fixed",
			SendElapsed:  round3(sendElapsed),
			TotalElapsed: round3(totalElapsed),
			TotalSent:    *count,
			Total:        *count,
			SuccessSends: atomic.LoadInt64(&successCount),
			FailedSends:  atomic.LoadInt64(&failedCount),
			RateTarget:   *rate,
			SendRate:     round2(float64(*count) / sendElapsed),
			Errors:       errors,
		}
		out, _ := json.Marshal(result)
		fmt.Println(string(out))
	}
}

func round2(f float64) float64 {
	return float64(int(f*100+0.5)) / 100
}

func round3(f float64) float64 {
	return float64(int(f*1000+0.5)) / 1000
}
