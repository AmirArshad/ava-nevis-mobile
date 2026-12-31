// The official package of llama.cpp has no part for the iOS simulator. This one has the same
// headers and loads no model, so the app builds and starts there and says that the model cannot
// be used. scripts/llama.sh builds it. It has every function that Sources/LlamaKit calls.
#include <llama.h>
#include <stddef.h>
#include <stdlib.h>

// scripts/check-bundle.sh can only judge a program that has a symbol of its own.
__attribute__((used, noinline)) static void llama_stub_cannot_run(void) { abort(); }

void llama_log_set(ggml_log_callback log_callback, void * user_data) {}
void llama_backend_init(void) {}

struct llama_model_params llama_model_default_params(void) { return(struct llama_model_params) {0}; }
struct llama_context_params llama_context_default_params(void) { return(struct llama_context_params) {0}; }
struct llama_sampler_chain_params llama_sampler_chain_default_params(void) { return(struct llama_sampler_chain_params) {0}; }

struct llama_model * llama_model_load_from_file(const char * path_model, struct llama_model_params params) { return NULL; }

// Without a model nothing below is ever called.
int32_t llama_batch_ext_add_token(struct llama_batch_ext * batch, llama_seq_id seq_id, llama_token id) { abort(); }
void llama_batch_ext_clear(struct llama_batch_ext * batch) { abort(); }
void llama_batch_ext_free(struct llama_batch_ext * batch) { abort(); }
struct llama_batch_ext * llama_batch_ext_init(struct llama_context * ctx) { abort(); }
bool llama_batch_ext_set_output_logits(struct llama_batch_ext * batch, int32_t idx, bool value) { abort(); }
bool llama_batch_ext_set_pos(struct llama_batch_ext * batch, int32_t idx, const llama_pos * pos) { abort(); }
void llama_free(struct llama_context * ctx) { abort(); }
float * llama_get_logits_ith(struct llama_context * ctx, int32_t i) { abort(); }
llama_memory_t llama_get_memory(const struct llama_context * ctx) { abort(); }
struct llama_context * llama_init_from_model(struct llama_model * model, struct llama_context_params params) { abort(); }
void llama_memory_clear(llama_memory_t mem, bool data) { abort(); }
void llama_model_free(struct llama_model * model) { abort(); }
const struct llama_vocab * llama_model_get_vocab(const struct llama_model * model) { abort(); }
int32_t llama_model_n_swa(const struct llama_model * model) { abort(); }
int32_t llama_process(struct llama_context * ctx, enum llama_process_type type, struct llama_batch_ext * batch) { abort(); }
void llama_sampler_accept(struct llama_sampler * smpl, llama_token token) { abort(); }
void llama_sampler_apply (struct llama_sampler * smpl, llama_token_data_array * cur_p) { abort(); }
void llama_sampler_chain_add(struct llama_sampler * chain, struct llama_sampler * smpl) { abort(); }
struct llama_sampler * llama_sampler_chain_init(struct llama_sampler_chain_params params) { abort(); }
void llama_sampler_free (struct llama_sampler * smpl) { abort(); }
struct llama_sampler * llama_sampler_init_dist(uint32_t seed) { abort(); }
struct llama_sampler * llama_sampler_init_grammar(const struct llama_vocab * vocab, const char * grammar_str, const char * grammar_root) { abort(); }
struct llama_sampler * llama_sampler_init_temp(float t) { abort(); }
struct llama_sampler * llama_sampler_init_top_k(int32_t k) { abort(); }
struct llama_sampler * llama_sampler_init_top_p(float p, size_t min_keep) { abort(); }
size_t llama_state_seq_get_data(struct llama_context * ctx, uint8_t * dst, size_t size, llama_seq_id seq_id) { abort(); }
size_t llama_state_seq_get_size(struct llama_context * ctx, llama_seq_id seq_id) { abort(); }
size_t llama_state_seq_set_data(struct llama_context * ctx, const uint8_t * src, size_t size, llama_seq_id dest_seq_id) { abort(); }
void llama_synchronize(struct llama_context * ctx) { abort(); }
int32_t llama_token_to_piece(const struct llama_vocab * vocab, llama_token token, char * buf, int32_t length, int32_t lstrip, bool special) { abort(); }
int32_t llama_tokenize(const struct llama_vocab * vocab, const char * text, int32_t text_len, llama_token * tokens, int32_t n_tokens_max, bool add_special, bool parse_special) { abort(); }
bool llama_vocab_is_eog(const struct llama_vocab * vocab, llama_token token) { abort(); }
int32_t llama_vocab_n_tokens(const struct llama_vocab * vocab) { abort(); }
