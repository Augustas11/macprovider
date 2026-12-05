package config

import "strings"

// NormalizeModelKey mirrors the coordinator's billing.NormalizeModelKey (the
// model equivalence routing and billing use), so a gateway per-model setting
// keyed by a catalog id also applies to that id's accepted aliases. The
// gateway is a separate module and cannot import the coordinator; keep the
// two in step. TestNormalizeModelKeyMatchesCoordinatorAliases pins the
// spellings that must collapse.
func NormalizeModelKey(model string) string {
	key := strings.ToLower(strings.TrimSpace(model))
	namespace := ""
	if slash := strings.IndexByte(key, '/'); slash >= 0 {
		namespace = key[:slash]
		switch namespace {
		case "mlx-community", "openai", "google", "meta-llama", "nvidia", "qwen":
			key = key[slash+1:]
		}
	}
	for _, suffix := range []string{"-free", "-mxfp4-q8", "-4bit", "-8bit"} {
		key = strings.TrimSuffix(key, suffix)
	}
	normalized := normalizeServedModelAlias(namespace, key)
	if catalogKey, ok := exactModelKeyAliases[normalized]; ok {
		return catalogKey
	}
	return normalized
}

var exactModelKeyAliases = map[string]string{
	"z-ai/glm-5.3-flash":                                    "zai-org/glm-5.3-flash",
	"jundot/glm-5.3-flash-oq4e-mtp":                         "zai-org/glm-5.3-flash",
	"z-ai/glm-5.3-flash-abliterated":                        "zai-org/glm-5.3-flash-abliterated",
	"grant-ai/glm-5.3-flash-abliterated-mlx":                "zai-org/glm-5.3-flash-abliterated",
	"z-ai/glm-5.3-flash-uncensored":                         "zai-org/glm-5.3-flash-uncensored",
	"solstice-ai/glm-5.3-flash-uncensored-mlx-oq4e-dflash2": "zai-org/glm-5.3-flash-uncensored",
	"frogggias/ripple-65b-preview-mlx":                      "ricursiveai/ripple-65b-preview",
	"liquidai/lfm3-1.7b-mlx":                                "liquidai/lfm3-1.7b",
	"rapid-mlx/nvidia-nemotron-3.5-bolt-74b-a9b-mlx":        "nemotron-3.5-bolt-74b-a9b",
	"minimax-m3.1-flash-oq3e-mtp":                           "minimaxai/minimax-m3.1-flash",
	"minimax/minimax-m3.1-flash":                            "minimaxai/minimax-m3.1-flash",
	"aug11/minimax-m3.1-flash-oq3e-mtp-abliterated":         "minimaxai/minimax-m3.1-flash-abliterated",
	"minimax/minimax-m3.1-flash-abliterated":                "minimaxai/minimax-m3.1-flash-abliterated",
	"tensorfold/deepseek-v4-flash-0731-mxfp4-mlx":           "deepseek/deepseek-v4-flash",
	"deepseek-ai/deepseek-v4-flash-0731":                    "deepseek/deepseek-v4-flash",
	"aug11/deepseek-v4-flash-0731-mxfp4-mlx-abliterated":    "deepseek/deepseek-v4-flash-abliterated",
	"latent-variable/qwen3.8-flash-next-heretic-2-oq4e-mtp": "qwen3.8-flash-next-abliterated",
	"inkling-2-mini-oq4e-mtp":                               "thinkingmachines/inkling-2-mini",
	"inkling-2-mini":                                        "thinkingmachines/inkling-2-mini",
	"aug11/inkling-2-mini-oq4e-mtp-uncensored":              "openuncensored/inkling-2-mini-uncensored",
	"inkling-2-mini-uncensored":                             "openuncensored/inkling-2-mini-uncensored",
	"autisticaf/huihui-qwen3.8-27b-abliterated-mlx":         "qwen3.8-27b-uncensored",
	"dolphin-mistral-24b-venice-edition":                    "cognitivecomputations/dolphin-mistral-24b-venice-edition",
	"daisyrose-27b":                                         "radixark/daisyrose-27b",
	"sage-s2.1-flash-oq4e-mtp":                              "hygaard/sage-s2.1-flash-oq4e-mtp",
	"gemma-4-26b-a4b-it":                                    "google-gemma-4-26b-a4b-it",
}

func normalizeServedModelAlias(namespace, key string) string {
	served := func(vendor string) bool {
		return namespace == "" || namespace == "mlx-community" || namespace == vendor
	}
	switch {
	case served("meta-llama") && strings.HasPrefix(key, "llama-"):
		return "meta-llama/" + key
	case served("meta-llama") && strings.HasPrefix(key, "meta-llama-"):
		return "meta-llama/" + strings.TrimPrefix(key, "meta-")
	case served("nvidia") && strings.HasPrefix(key, "nvidia-nemotron-"):
		return strings.TrimPrefix(key, "nvidia-")
	case served("openai") && strings.HasPrefix(key, "gpt-oss-"):
		return "openai/" + key
	case served("z-ai") && strings.HasPrefix(key, "glm-"):
		return "z-ai/" + key
	default:
		return key
	}
}
