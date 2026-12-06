package config

// KnownDemandModelID reports whether model names a catalog row (or a fixed
// test id) the demand telemetry may store as itself (SPEC-006-R028). It
// matches by the coordinator's model equivalence, NormalizeModelKey, so the
// catalog key, its served artifact id, its OpenRouter-style slug and their
// case variants all resolve; anything else is stored as unknown_model_id.
// The router's request sanitizer and the SQLite store's validator both read
// this one list (#2530 5.4).
func KnownDemandModelID(model string) bool {
	_, ok := knownDemandModelKeys[NormalizeModelKey(model)]
	return ok
}

// knownDemandModelSpellings holds one or more spellings per demand-eligible
// model. Only their NormalizeModelKey values are kept.
var knownDemandModelSpellings = []string{
	"llama", "qwen", "test-model", "model-a", "model-b", "model-c",
	"openai/gpt-oss-20b",
	"google/gemma-4-26b-a4b-it",
	"google-gemma-4-26b-a4b-it",
	"nvidia/nemotron-3-nano-30b-a3b",
	"nvidia/nemotron-3.5-lightning-30b-a3b",
	"nvidia/nemotron-3.5-bolt-74b-a9b",
	"qwen/qwen2.5-coder-32b-instruct",
	"qwen2.5-coder-32b-instruct",
	"meta-llama/llama-3.2-3b-instruct",
	"meta-llama/llama-3.1-8b-instruct",
	"qwen/qwen3-8b",
	"qwen3-8b",
	"openai/gpt-oss-120b",
	"qwen/qwen3-32b",
	"qwen3-32b",
	"qwen/qwen3-coder-30b-a3b-instruct",
	"qwen3-coder-30b-a3b-instruct",
	"qwen/qwen3.8-27b",
	"thinkingmachines/inkling-2-mini",
	"openuncensored/inkling-2-mini-uncensored",
	"qwen/qwen3.8-27b-uncensored",
	"cognitivecomputations/dolphin-mistral-24b-venice-edition",
	"radixark/daisyrose-27b",
	"qwen/qwen3.5-27b",
	"qwen/qwen3.6-27b",
	"qwen/qwen3.6-35b-a3b",
	"qwen/qwen3.5-35b-a3b",
	"qwen/qwen3-30b-a3b-instruct-2507",
	"z-ai/glm-4.5-air",
	"zai-org/glm-5.3-flash",
	"z-ai/glm-5.3-flash",
	"zai-org/glm-5.3-flash-abliterated",
	"z-ai/glm-5.3-flash-abliterated",
	"zai-org/glm-5.3-flash-uncensored",
	"z-ai/glm-5.3-flash-uncensored",
	"hygaard/sage-s2.1-flash-oq4e-mtp",
	"ricursiveai/ripple-65b-preview",
	"liquidai/lfm3-1.7b",
	"minimaxai/minimax-m3.1-flash",
	"minimax/minimax-m3.1-flash",
	"minimaxai/minimax-m3.1-flash-abliterated",
	"minimax/minimax-m3.1-flash-abliterated",
	"deepseek/deepseek-v4-flash",
	"deepseek/deepseek-v4-flash-abliterated",
	"qwen/qwen3.8-flash-next-abliterated",
	"mlx-community/gpt-oss-20b-MXFP4-Q4",
	"mlx-community/gpt-oss-20b-MXFP4-Q8",
	"mlx-community/gpt-oss-120b-4bit",
	"mlx-community/gemma-4-26b-a4b-it-4bit",
	"mlx-community/NVIDIA-Nemotron-3-Nano-30B-A3B-4bit",
	"mlx-community/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-4bit",
	"rapid-mlx/NVIDIA-Nemotron-3.5-Bolt-74B-A9B-MLX-4bit",
	"mlx-community/Qwen2.5-7B-Instruct-4bit",
	"mlx-community/Qwen2.5-Coder-32B-Instruct-4bit",
	"mlx-community/Llama-3.2-3B-Instruct-4bit",
	"mlx-community/Meta-Llama-3.1-8B-Instruct-4bit",
	"mlx-community/Qwen3-8B-4bit",
	"mlx-community/Qwen3-32B-4bit",
	"mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit",
	"mlx-community/Qwen3.8-27B-4bit",
	"mlx-community/Inkling-2-Mini-oQ4e-mtp",
	"aug11/Inkling-2-Mini-oQ4e-mtp-uncensored",
	"AutisticAF/Huihui-Qwen3.8-27B-abliterated-mlx-4Bit",
	"mlx-community/Dolphin-Mistral-24B-Venice-Edition-4bit",
	"mlx-community/DaisyRose-27B-4bit",
	"mlx-community/Qwen3.5-27B-4bit",
	"mlx-community/Qwen3.5-9B-4bit",
	"mlx-community/Qwen3.6-27B-4bit",
	"mlx-community/Qwen3.6-35B-A3B-4bit",
	"mlx-community/Qwen3.5-35B-A3B-4bit",
	"mlx-community/Qwen3-30B-A3B-Instruct-2507-4bit",
	"mlx-community/Ministral-3-3B-Instruct-2512-4bit",
	"Ministral-3-3B-Instruct-2512-4bit",
	"Qwen3.5-9B-4bit",
	"mlx-community/GLM-4.5-Air-4bit",
	"Jundot/GLM-5.3-Flash-oQ4e-mtp",
	"grant-ai/GLM-5.3-Flash-Abliterated-MLX-4bit",
	"Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
	"Hygaard/Sage-S2.1-Flash-oQ4e-mtp",
	"frogggias/Ripple-65B-Preview-MLX-4bit",
	"LiquidAI/LFM3-1.7B-MLX-4bit",
	"LiquidAI/LFM3-1.7B-MLX-8bit",
	"mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp",
	"aug11/MiniMax-M3.1-Flash-oQ3e-mtp-abliterated",
	"TensorFold/DeepSeek-V4-Flash-0731-MXFP4-MLX",
	"aug11/DeepSeek-V4-Flash-0731-MXFP4-MLX-abliterated",
	"latent-variable/Qwen3.8-Flash-Next-heretic-2-oQ4e-mtp",
	"prism-ml/Ternary-Bonsai-2-2B-mlx-2bit",
	"qwen2-vl-2b-instruct",
	"mlx-community/Qwen2-VL-2B-Instruct-4bit",
	"deepseek/deepseek-v4.1-flash-uncensored",
	"moonshotai/kimi-k3.1-pro-uncensored",
	"zai-org/glm-5.3-uncensored",
	"qwen/qwen-4-35b-a3b-uncensored",
}

var knownDemandModelKeys = func() map[string]struct{} {
	keys := make(map[string]struct{}, len(knownDemandModelSpellings))
	for _, model := range knownDemandModelSpellings {
		keys[NormalizeModelKey(model)] = struct{}{}
	}
	return keys
}()
