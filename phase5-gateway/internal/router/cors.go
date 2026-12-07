package router

import (
	"net/http"
	"strings"
)

const corsMaxAge = "3600"

var corsAllowedHeaders = "Accept, Anthropic-Beta, Anthropic-Version, Authorization, Content-Type, Idempotency-Key, X-Api-Key, X-Demo-Token, X-MacProvider-Pool-Select, X-MacProvider-Privacy-Mode, X-MacProvider-Session-Signature, X-MacProvider-Session-Timestamp, X-Request-ID"

func (s *Server) withCORS(method string, next http.Handler) http.Handler {
	return s.withCORSMethods([]string{method}, next)
}

func (s *Server) withCORSWithCredentials(method string, next http.Handler) http.Handler {
	return s.withCORSMethodsCredentials([]string{method}, next, true)
}

func (s *Server) withCORSMethods(methods []string, next http.Handler) http.Handler {
	return s.withCORSMethodsCredentials(methods, next, false)
}

func (s *Server) withCORSMethodsCredentials(methods []string, next http.Handler, allowCredentials bool) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		origin := r.Header.Get("Origin")
		allowed := s.corsOriginAllowed(origin)
		if r.Method == http.MethodOptions {
			requestedMethod := r.Header.Get("Access-Control-Request-Method")
			methodAllowed := false
			for _, method := range methods {
				if requestedMethod == method {
					methodAllowed = true
					break
				}
			}
			if !allowed || !methodAllowed {
				w.WriteHeader(http.StatusNoContent)
				return
			}
			setCORSHeadersCredentials(w.Header(), origin, allowCredentials)
			w.Header().Set("Access-Control-Allow-Methods", strings.Join(methods, ", "))
			w.Header().Set("Access-Control-Allow-Headers", corsAllowedHeaders)
			w.Header().Set("Access-Control-Max-Age", corsMaxAge)
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if allowed {
			setCORSHeadersCredentials(w.Header(), origin, allowCredentials)
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) corsOriginAllowed(origin string) bool {
	if origin == "" {
		return false
	}
	for _, allowed := range s.cfg.CORS.AllowedOrigins {
		if origin == allowed {
			return true
		}
	}
	return false
}

func setCORSHeaders(h http.Header, origin string) {
	setCORSHeadersCredentials(h, origin, false)
}

func setCORSHeadersCredentials(h http.Header, origin string, allowCredentials bool) {
	h.Set("Access-Control-Allow-Origin", origin)
	if allowCredentials {
		h.Set("Access-Control-Allow-Credentials", "true")
	} else {
		h.Set("Access-Control-Allow-Credentials", "false")
	}
	h.Set("Access-Control-Expose-Headers", "X-Request-ID, X-MacProvider-Privacy-Mode, X-MacProvider-Privacy-Mode-Disclosure, X-MacProvider-Route-Trace")
	h.Add("Vary", "Origin")
}
