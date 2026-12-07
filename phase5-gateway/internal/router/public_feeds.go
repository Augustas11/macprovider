package router

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Public unauthenticated buyer-host feeds (issue #1004). These are
// already served on coordinator.malibu.tech / stats.malibu.tech; the
// buyer API host must mount the same GET paths so SDKs using
// base_url=https://api.malibu.tech/v1 can read prices and pool snapshot.
const (
	// Match coordinator signed-feed contracts in
	// phase4-coordinator/internal/buyer/autotune_feeds.go
	// (maxAutotuneFeedBytes / maxAutotuneSidecarBytes). A valid
	// rate-card between 1 MiB and 4 MiB must pass through api.malibu.tech.
	publicRateCardMaxBytes    = 4 << 20
	publicRateCardSigMaxBytes = 16 << 10
	publicStatsMaxBytes       = 1 << 20
	publicUpstreamTimeout     = 10 * time.Second
	publicStatsCacheTTL       = 30 * time.Second
	publicRateCardCacheTTL    = 5 * time.Minute
	publicStatsRPM            = 60
)

const (
	publicRateCardPath                = "/v1/rate-card"
	publicRateCardSigPath             = "/v1/rate-card.sig"
	publicStatsPath                   = "/v1/stats/overview"
	publicStatsRoutabilityPath        = "/v1/stats/routability"
	publicStatsModelsPath             = "/v1/stats/models"
	publicStatsProvidersPath          = "/v1/stats/providers"
	publicStatsGenesisLeaderboardPath = "/v1/stats/genesis-leaderboard"
)

var errInvalidPublicUpstream = errors.New("invalid public upstream")

var publicUpstreamHeaderAllowlist = []string{
	"Content-Type",
	"Cache-Control",
	"ETag",
	"Last-Modified",
	"Expires",
	"Retry-After",
	"Allow",
	"Vary",
	"X-Stats-Generated-At",
}

var publicUpstreamAllowedHeaders = func() map[string]bool {
	allowed := make(map[string]bool, len(publicUpstreamHeaderAllowlist))
	for _, name := range publicUpstreamHeaderAllowlist {
		allowed[http.CanonicalHeaderKey(name)] = true
	}
	return allowed
}()

type publicFeedCacheEntry struct {
	expiresAt time.Time
	status    int
	header    http.Header
	body      []byte
}

type publicFeedFetch struct {
	status       int
	header       http.Header
	body         []byte
	transportErr bool
	gatewayErr   bool
}

func isPublicStatsPath(path string) bool {
	switch path {
	case publicStatsPath, publicStatsRoutabilityPath, publicStatsModelsPath, publicStatsProvidersPath, publicStatsGenesisLeaderboardPath, "/v1/network-stats":
		return true
	default:
		return false
	}
}

func isRateCardPairPath(path string) bool {
	return path == publicRateCardPath || path == publicRateCardSigPath
}

func publicFeedMaxBytes(upstreamPath string) int64 {
	switch upstreamPath {
	case publicRateCardPath:
		return publicRateCardMaxBytes
	case publicRateCardSigPath:
		return publicRateCardSigMaxBytes
	default:
		return publicStatsMaxBytes
	}
}

func publicFeedCacheTTL(upstreamPath string) time.Duration {
	if isPublicStatsPath(upstreamPath) {
		return publicStatsCacheTTL
	}
	return publicRateCardCacheTTL
}

func (s *Server) handlePublicRateCard(w http.ResponseWriter, r *http.Request) {
	s.proxyPublicUpstream(w, r, s.coordinatorBuyerURL(), publicRateCardPath, "coordinator_rate_card_error", "Coordinator rate-card error")
}

func (s *Server) handlePublicRateCardSig(w http.ResponseWriter, r *http.Request) {
	s.proxyPublicUpstream(w, r, s.coordinatorBuyerURL(), publicRateCardSigPath, "coordinator_rate_card_error", "Coordinator rate-card error")
}

func (s *Server) handlePublicStatsOverview(w http.ResponseWriter, r *http.Request) {
	s.proxyPublicUpstream(w, r, s.coordinatorOperatorURL(), publicStatsPath, "coordinator_stats_error", "Coordinator stats error")
}

func (s *Server) handlePublicStatsRoutability(w http.ResponseWriter, r *http.Request) {
	s.proxyPublicUpstream(w, r, s.coordinatorOperatorURL(), publicStatsRoutabilityPath, "coordinator_stats_error", "Coordinator stats error")
}

func (s *Server) handlePublicStatsModels(w http.ResponseWriter, r *http.Request) {
	s.proxyPublicUpstream(w, r, s.coordinatorOperatorURL(), publicStatsModelsPath, "coordinator_stats_error", "Coordinator stats error")
}

func (s *Server) handlePublicStatsProviders(w http.ResponseWriter, r *http.Request) {
	s.proxyPublicUpstream(w, r, s.coordinatorOperatorURL(), publicStatsProvidersPath, "coordinator_stats_error", "Coordinator stats error")
}

func (s *Server) handlePublicStatsGenesisLeaderboard(w http.ResponseWriter, r *http.Request) {
	s.proxyPublicUpstream(w, r, s.coordinatorOperatorURL(), publicStatsGenesisLeaderboardPath, "coordinator_stats_error", "Coordinator stats error")
}

func (s *Server) proxyPublicUpstream(w http.ResponseWriter, r *http.Request, baseURL, upstreamPath, errorCode, errorMessage string) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		writeError(w, http.StatusMethodNotAllowed, "invalid_request_error", "method_not_allowed", "Method not allowed")
		return
	}
	if isPublicStatsPath(upstreamPath) && !s.admitPublicStatsFeed(w, r, upstreamPath) {
		return
	}
	if cached, ok := s.lookupPublicFeed(upstreamPath); ok {
		writePublicFeed(w, r.Method, cached.status, cached.header, cached.body)
		return
	}
	if isRateCardPairPath(upstreamPath) {
		s.proxyRateCardPair(w, r, baseURL, upstreamPath, errorCode, errorMessage)
		return
	}
	s.proxySinglePublicFeed(w, r, baseURL, upstreamPath, errorCode, errorMessage)
}

func (s *Server) admitPublicStatsFeed(w http.ResponseWriter, r *http.Request, upstreamPath string) bool {
	if s == nil || s.publicStatsLimits == nil {
		return true
	}
	ip := s.clientIP(r)
	if ip == "" {
		ip = "unknown"
	}
	decision := s.publicStatsLimits.allow(ip+"|"+upstreamPath, s.now())
	if decision.Admitted {
		return true
	}
	w.Header().Set("Retry-After", strconv.Itoa(decision.RetryAfterSeconds))
	w.Header().Set("Cache-Control", "public, max-age=30, s-maxage=30, stale-while-revalidate=60")
	w.Header().Set("Vary", "Accept-Encoding, Origin")
	writeJSON(w, http.StatusTooManyRequests, map[string]any{"error": map[string]any{
		"code":                "rate_limited",
		"message":             "rate limited",
		"retry_after_seconds": decision.RetryAfterSeconds,
	}})
	return false
}

func (s *Server) proxySinglePublicFeed(w http.ResponseWriter, r *http.Request, baseURL, upstreamPath, errorCode, errorMessage string) {
	ctx, cancel := context.WithTimeout(r.Context(), publicUpstreamTimeout)
	defer cancel()
	fetched := s.fetchPublicFeed(ctx, r, baseURL, upstreamPath, true)
	s.writeFetchedPublicFeed(w, r, fetched, errorCode, errorMessage)
	if fetched.status == http.StatusOK && !fetched.transportErr && !fetched.gatewayErr {
		s.storePublicFeed(upstreamPath, fetched.status, fetched.header, fetched.body)
	}
}

func (s *Server) proxyRateCardPair(w http.ResponseWriter, r *http.Request, baseURL, requestedPath, errorCode, errorMessage string) {
	ctx, cancel := context.WithTimeout(r.Context(), publicUpstreamTimeout)
	defer cancel()

	var (
		bodyFetch publicFeedFetch
		sigFetch  publicFeedFetch
		wg        sync.WaitGroup
	)
	wg.Add(2)
	go func() {
		defer wg.Done()
		bodyFetch = s.fetchPublicFeed(ctx, r, baseURL, publicRateCardPath, requestedPath == publicRateCardPath)
	}()
	go func() {
		defer wg.Done()
		sigFetch = s.fetchPublicFeed(ctx, r, baseURL, publicRateCardSigPath, requestedPath == publicRateCardSigPath)
	}()
	wg.Wait()

	if bodyFetch.status == http.StatusOK && !bodyFetch.transportErr && !bodyFetch.gatewayErr &&
		sigFetch.status == http.StatusOK && !sigFetch.transportErr && !sigFetch.gatewayErr {
		s.storeRateCardPair(bodyFetch, sigFetch)
	}

	requested := bodyFetch
	if requestedPath == publicRateCardSigPath {
		requested = sigFetch
	}
	s.writeFetchedPublicFeed(w, r, requested, errorCode, errorMessage)
}

func (s *Server) writeFetchedPublicFeed(w http.ResponseWriter, r *http.Request, fetched publicFeedFetch, errorCode, errorMessage string) {
	if fetched.transportErr {
		writeError(w, http.StatusServiceUnavailable, "service_unavailable", "coordinator_unavailable", "Coordinator unavailable")
		return
	}
	if fetched.gatewayErr {
		writeError(w, http.StatusBadGateway, "api_error", errorCode, errorMessage)
		return
	}
	writePublicFeed(w, r.Method, fetched.status, fetched.header, fetched.body)
}

func (s *Server) fetchPublicFeed(ctx context.Context, clientReq *http.Request, baseURL, upstreamPath string, forwardIfNoneMatch bool) publicFeedFetch {
	target, err := publicUpstreamURL(baseURL, upstreamPath)
	if err != nil {
		return publicFeedFetch{transportErr: true}
	}
	upReq, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return publicFeedFetch{transportErr: true}
	}
	upReq.Header.Set("X-Request-ID", requestID(clientReq))
	if accept := strings.TrimSpace(clientReq.Header.Get("Accept")); accept != "" {
		upReq.Header.Set("Accept", accept)
	}
	if forwardIfNoneMatch {
		if match := strings.TrimSpace(clientReq.Header.Get("If-None-Match")); match != "" {
			upReq.Header.Set("If-None-Match", match)
		}
	}
	if ip := s.clientIP(clientReq); ip != "" {
		upReq.Header.Set("X-Real-IP", ip)
		upReq.Header.Set("X-Forwarded-For", ip)
	}
	resp, err := s.doPublicUpstream(upReq)
	if err != nil {
		return publicFeedFetch{transportErr: true}
	}
	defer resp.Body.Close()
	if isDisallowedPublicUpstreamStatus(resp.StatusCode) {
		return publicFeedFetch{gatewayErr: true}
	}
	limit := publicFeedMaxBytes(upstreamPath)
	body, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return publicFeedFetch{gatewayErr: true}
	}
	if int64(len(body)) > limit {
		return publicFeedFetch{gatewayErr: true}
	}
	return publicFeedFetch{
		status: resp.StatusCode,
		header: resp.Header,
		body:   body,
	}
}

func (s *Server) lookupPublicFeed(upstreamPath string) (publicFeedCacheEntry, bool) {
	if s == nil || s.publicFeedCache == nil {
		return publicFeedCacheEntry{}, false
	}
	now := time.Now().UTC()
	if s.now != nil {
		now = s.now()
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	if isRateCardPairPath(upstreamPath) {
		body, okBody := s.publicFeedCache[publicRateCardPath]
		sig, okSig := s.publicFeedCache[publicRateCardSigPath]
		if !okBody || !okSig || !publicFeedCacheFresh(body, now) || !publicFeedCacheFresh(sig, now) {
			return publicFeedCacheEntry{}, false
		}
		if upstreamPath == publicRateCardPath {
			return body, true
		}
		return sig, true
	}
	entry, ok := s.publicFeedCache[upstreamPath]
	if !ok || !publicFeedCacheFresh(entry, now) {
		return publicFeedCacheEntry{}, false
	}
	return entry, true
}

func publicFeedCacheFresh(entry publicFeedCacheEntry, now time.Time) bool {
	return !entry.expiresAt.IsZero() && now.Before(entry.expiresAt)
}

func (s *Server) storePublicFeed(upstreamPath string, status int, header http.Header, body []byte) {
	if s == nil || s.publicFeedCache == nil {
		return
	}
	now := time.Now().UTC()
	if s.now != nil {
		now = s.now()
	}
	s.mu.Lock()
	s.publicFeedCache[upstreamPath] = publicFeedCacheEntry{
		expiresAt: now.Add(publicFeedCacheTTL(upstreamPath)),
		status:    status,
		header:    cloneHeader(header),
		body:      append([]byte(nil), body...),
	}
	s.mu.Unlock()
}

func (s *Server) storeRateCardPair(body, sig publicFeedFetch) {
	if s == nil || s.publicFeedCache == nil {
		return
	}
	now := time.Now().UTC()
	if s.now != nil {
		now = s.now()
	}
	expiresAt := now.Add(publicRateCardCacheTTL)
	s.mu.Lock()
	s.publicFeedCache[publicRateCardPath] = publicFeedCacheEntry{
		expiresAt: expiresAt,
		status:    body.status,
		header:    cloneHeader(body.header),
		body:      append([]byte(nil), body.body...),
	}
	s.publicFeedCache[publicRateCardSigPath] = publicFeedCacheEntry{
		expiresAt: expiresAt,
		status:    sig.status,
		header:    cloneHeader(sig.header),
		body:      append([]byte(nil), sig.body...),
	}
	s.mu.Unlock()
}

func writePublicFeed(w http.ResponseWriter, method string, status int, header http.Header, body []byte) {
	copyPublicUpstreamHeaders(w.Header(), header, status)
	w.WriteHeader(status)
	if method == http.MethodHead {
		return
	}
	_, _ = w.Write(body)
}

func (s *Server) doPublicUpstream(req *http.Request) (*http.Response, error) {
	client := s.client
	if client == nil {
		client = http.DefaultClient
	}
	noRedirect := *client
	noRedirect.CheckRedirect = func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}
	return noRedirect.Do(req)
}

func publicUpstreamURL(baseURL, path string) (string, error) {
	base, err := url.Parse(strings.TrimRight(strings.TrimSpace(baseURL), "/"))
	if err != nil {
		return "", err
	}
	if (base.Scheme != "http" && base.Scheme != "https") || base.Host == "" {
		return "", errInvalidPublicUpstream
	}
	resolved := base.JoinPath(path)
	resolved.RawQuery = ""
	resolved.Fragment = ""
	resolved.User = nil
	return resolved.String(), nil
}

func isDisallowedPublicUpstreamStatus(status int) bool {
	return status >= 300 && status < 400 && status != http.StatusNotModified
}

func copyPublicUpstreamHeaders(dst, src http.Header, status int) {
	for key, values := range src {
		canon := http.CanonicalHeaderKey(key)
		if !publicUpstreamAllowedHeaders[canon] {
			continue
		}
		if canon != "Vary" {
			dst.Del(canon)
		}
		for _, value := range values {
			if strings.TrimSpace(value) == "" {
				continue
			}
			dst.Add(canon, value)
		}
	}
	if status != http.StatusNotModified && dst.Get("Content-Type") == "" {
		dst.Set("Content-Type", "application/json")
	}
}

func cloneHeader(h http.Header) http.Header {
	out := make(http.Header, len(h))
	for key, values := range h {
		out[key] = append([]string(nil), values...)
	}
	return out
}
