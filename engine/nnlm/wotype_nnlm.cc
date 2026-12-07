// librime 滤镜 wotype_nnlm_filter：万象的整句用 WowType 的整句增强模型重排，
// 并在开启模糊音时优先字面精确匹配（单字、词组、整句统一按模糊音失配数降权，同时补回被生僻模糊词挡住的精确短句）。
//
// 整句打分：
//
//     分 = 模型的 log P(句子 | <s>) + beta × 词频分 + gamma ×［是万象原来的第一句］ − fuzzy_penalty × 模糊音节数
//     词频分 = Σ 各词的权重（ln 词频 − ln 1e8 + 拼写的可信度）+ 词数 × word_bonus
//
// 词组重排（仅在 wotype_nnlm/fuzzy 为 true、全拼开模糊音时启用）：
//   取最前面同跨度的词库 Phrase（不碰用户学到的 commit_count > 0），按「权重 − 模糊罚分 × 模糊音节数」稳定重排，
//   单字（si/zi/ci/li）精确匹配强优先，多字高频模糊词（zidao → 知道、renzen → 认真）仍能排第一。
//   若某个多音节输入（如 yaoshangxian）因为命中了生僻模糊词（瑶山乡）导致 librime 跳过造句，
//   则按音节切分查精确短句并与该词一起交给模型打分，胜出时放在第 1 位。

#include <rime/candidate.h>
#include <rime/common.h>
#include <rime/config.h>
#include <rime/context.h>
#include <rime/engine.h>
#include <rime/filter.h>
#include <rime/registry.h>
#include <rime/schema.h>
#include <rime/segmentation.h>
#include <rime/ticket.h>
#include <rime/translation.h>
#include <rime/translator.h>
#include <rime/gear/translator_commons.h>
#include <rime_api.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <mutex>
#include <string>
#include <vector>

#include "nnlm_model.h"

namespace wotype_nnlm {

using std::string;
using std::u32string;
using std::vector;

static u32string decode(const string &s) {
  u32string out;
  for (size_t i = 0; i < s.size();) {
    unsigned char c = s[i];
    int n = c < 0x80 ? 1 : c < 0xe0 ? 2 : c < 0xf0 ? 3 : 4;
    char32_t cp = n == 1 ? c : c & (0x7f >> n);
    for (int k = 1; k < n && i + k < s.size(); k++) cp = cp << 6 | (s[i + k] & 0x3f);
    out.push_back(cp);
    i += n;
  }
  return out;
}

// 声调元音转纯小写字母（āáǎà→a、üǖǘǚǜ→v……），用于把万象词典注释里的带调拼音转成无调全拼
static char strip_tone(char32_t cp) {
  if (cp >= 'a' && cp <= 'z') return (char)cp;
  if (cp >= 'A' && cp <= 'Z') return (char)(cp - 'A' + 'a');
  switch (cp) {
    case 0x0101: case 0x00E1: case 0x01CE: case 0x00E0: return 'a';  // ā á ǎ à
    case 0x0113: case 0x00E9: case 0x011B: case 0x00E8: return 'e';  // ē é ě è
    case 0x012B: case 0x00ED: case 0x01D0: case 0x00EC: return 'i';  // ī í ǐ ì
    case 0x014D: case 0x00F3: case 0x01D2: case 0x00F2: return 'o';  // ō ó ǒ ò
    case 0x016B: case 0x00FA: case 0x01D4: case 0x00F9: return 'u';  // ū ú ǔ ù
    case 0x00FC: case 0x01D6: case 0x01D8: case 0x01DA: case 0x01DC: return 'v';  // ü ǖ ǘ ǚ ǜ
    case 0x0144: case 0x0148: case 0x01F9: return 'n';  // ń ň ǹ
    case 0x1E3F: return 'm';  // ḿ
    default: return 0;
  }
}

// 归一化单个音节：去声调、去辅助码（; 之后）与数字声调，合并 jqxy 的 v/u 和 lve/nve 等非模糊等价拼法
static string normalize_syllable(const string &raw) {
  string out;
  out.reserve(raw.size());
  for (char32_t cp : decode(raw)) {
    if (cp == ';') break;
    char c = strip_tone(cp);
    if (c) out.push_back(c);
  }
  if (out == "n") return "en";
  if (out == "m") return "me";
  if (out == "ng") return "eng";
  if (out.size() >= 2 && (out[0] == 'j' || out[0] == 'q' || out[0] == 'x' || out[0] == 'y') && out[1] == 'v') {
    out[1] = 'u';
  }
  if (out == "lve") return "lue";
  if (out == "nve") return "nue";
  return out;
}

static vector<string> split_syllables(const string &s, bool stop_at_tilde) {
  vector<string> out;
  size_t i = 0, n = s.size();
  while (i < n) {
    while (i < n && (s[i] == ' ' || s[i] == '\'' || s[i] == '\t')) i++;
    if (i >= n) break;
    if (stop_at_tilde && s[i] == '~') break;
    size_t j = i;
    while (j < n && s[j] != ' ' && s[j] != '\'' && s[j] != '\t') j++;
    string tok = normalize_syllable(s.substr(i, j - i));
    if (!tok.empty()) out.push_back(std::move(tok));
    i = j;
  }
  return out;
}

static bool is_abbrev_of(const string &typed, const string &dict) {
  if (typed.size() == 1 && !dict.empty() && dict[0] == typed[0]) return true;
  if ((typed == "zh" || typed == "ch" || typed == "sh") && dict.size() >= 2 && dict.compare(0, 2, typed) == 0) {
    return true;
  }
  return false;
}

// 比较用户输入（preedit）与词典真实读音（comment）之间有多少个模糊音失配音节；
// 无法对齐（如没有拼音注释、英文词、简拼）时返回 0。
static int count_fuzzy_mismatches(const string &preedit, const string &comment, int *out_syllables = nullptr) {
  if (preedit.empty() || comment.empty()) return 0;
  vector<string> typed = split_syllables(preedit, false);
  if (out_syllables) *out_syllables = (int)typed.size();
  if (typed.empty()) return 0;
  vector<string> dict = split_syllables(comment, true);
  if (dict.size() < typed.size()) return 0;
  int mismatches = 0;
  for (size_t i = 0; i < typed.size(); i++) {
    if (typed[i] == dict[i]) continue;
    if (is_abbrev_of(typed[i], dict[i])) continue;
    mismatches++;
  }
  return mismatches;
}

// 模型一个进程一份（几个会话共用），按文件路径认；只在 g_mutex 下用
static std::mutex g_mutex;
static std::unique_ptr<Model> g_model;
static string g_model_path;
static string g_error;

static Model *model_for(const string &path) {
  if (path != g_model_path) {
    g_model_path = path;
    g_model = Model::Load(path, &g_error);
  }
  return g_model.get();
}

class NnlmFilter : public rime::Filter {
 public:
  explicit NnlmFilter(const rime::Ticket &ticket) : Filter(ticket) {
    if (rime::Config *config = engine_->schema() ? engine_->schema()->config() : nullptr) {
      config->GetString("wotype_nnlm/model", &path_);
      config->GetDouble("wotype_nnlm/beta", &beta_);
      config->GetDouble("wotype_nnlm/gamma", &gamma_);
      config->GetDouble("wotype_nnlm/word_bonus", &word_bonus_);
      config->GetInt("wotype_nnlm/min_syllables", &min_syllables_);
      config->GetBool("wotype_nnlm/fuzzy", &fuzzy_);
      config->GetDouble("wotype_nnlm/sentence_fuzzy_penalty", &sentence_fuzzy_penalty_);
      config->GetDouble("wotype_nnlm/phrase_fuzzy_penalty", &phrase_fuzzy_penalty_);
      config->GetDouble("wotype_nnlm/single_fuzzy_penalty", &single_fuzzy_penalty_);
      config->GetBool("wotype_nnlm/debug", &debug_);
    }
    if (!path_.empty()) {
      std::lock_guard<std::mutex> lock(g_mutex);
      model_for(path_);
    }
  }

  rime::an<rime::Translation> Apply(rime::an<rime::Translation> translation, rime::CandidateList *candidates) override {
    vector<rime::an<rime::Candidate>> taken;
    vector<size_t> sentence_at;  // taken 里哪几个是整句
    size_t peek_limit = fuzzy_ ? kFuzzyPeek : kPeek;
    while (!translation->exhausted() && taken.size() < peek_limit) {
      auto cand = translation->Peek();
      if (!cand) break;
      bool is_sentence = sentence_of(cand) != nullptr;
      if (!fuzzy_ && !is_sentence && !sentence_at.empty()) break;
      // 模糊音模式下，整句之后再多看一段词组，顺便把首屏词组也按精确优先排好；非整句时只看到首段同跨度词组结束
      if (fuzzy_ && !sentence_at.empty() && !is_sentence && taken.size() >= sentence_at.back() + 1) break;
      if (fuzzy_ && sentence_at.empty() && !taken.empty()) {
        if (cand->start() != taken[0]->start() || cand->end() != taken[0]->end()) break;
      }
      if (is_sentence) sentence_at.push_back(taken.size());
      taken.push_back(cand);
      translation->Next();
    }
    if (taken.empty()) return translation;

    if (!sentence_at.empty()) {
      auto [best, fallback] = pick(taken, sentence_at);
      vector<rime::an<rime::Candidate>> out;
      for (size_t i = 0; i < taken.size(); i++) {
        if (i == sentence_at[0]) {
          out.push_back(taken[best]);
          if (fallback != best) out.push_back(taken[fallback]);
        } else if (std::find(sentence_at.begin(), sentence_at.end(), i) == sentence_at.end()) {
          out.push_back(taken[i]);
        }
      }
      return merge(out, translation);
    }

    if (fuzzy_) {
      rerank_phrases(taken);
      maybe_recover_exact_sentence(taken);
    }
    return merge(taken, translation);
  }

 private:
  static constexpr size_t kPeek = 80;
  static constexpr size_t kFuzzyPeek = 64;

  static rime::an<rime::Sentence> sentence_of(const rime::an<rime::Candidate> &cand) {
    return rime::As<rime::Sentence>(rime::Candidate::GetGenuineCandidate(cand));
  }

  static rime::an<rime::Phrase> phrase_of(const rime::an<rime::Candidate> &cand) {
    return rime::As<rime::Phrase>(rime::Candidate::GetGenuineCandidate(cand));
  }

  static rime::an<rime::Translation> merge(const vector<rime::an<rime::Candidate>> &head, rime::an<rime::Translation> rest) {
    auto fifo = rime::New<rime::FifoTranslation>();
    for (const auto &c : head) fifo->Append(c);
    return fifo + rest;
  }

  // 词组重排：同跨度的词库 Phrase 按「权重 − 模糊罚分 × 失配音节数」稳定重排，不碰用户学到的词和其他类型候选
  void rerank_phrases(vector<rime::an<rime::Candidate>> &taken) {
    if (taken.size() < 2) return;
    size_t span_start = taken[0]->start(), span_end = taken[0]->end();
    struct Scored {
      size_t index;
      double score;
    };
    vector<size_t> positions;
    vector<Scored> items;
    bool any_fuzzy = false;
    for (size_t i = 0; i < taken.size(); i++) {
      if (taken[i]->start() != span_start || taken[i]->end() != span_end) break;
      auto p = phrase_of(taken[i]);
      if (!p || sentence_of(taken[i])) continue;
      // 跳过自定义短语、英文、补全词、用户学到的词
      if (p->entry().commit_count > 0 || p->entry().remaining_code_length > 0) continue;
      string comment = p->comment();
      string preedit = p->preedit();
      if (comment.empty() || preedit.empty()) continue;
      int syls = 0;
      int mm = count_fuzzy_mismatches(preedit, comment, &syls);
      if (mm > 0) any_fuzzy = true;
      double penalty = (syls <= 1 ? single_fuzzy_penalty_ : phrase_fuzzy_penalty_);
      positions.push_back(i);
      items.push_back({i, p->weight() - penalty * mm});
    }
    if (!any_fuzzy || items.size() < 2) return;
    std::stable_sort(items.begin(), items.end(), [](const Scored &a, const Scored &b) {
      return a.score > b.score;
    });
    vector<rime::an<rime::Candidate>> reordered(positions.size());
    for (size_t k = 0; k < positions.size(); k++) reordered[k] = taken[items[k].index];
    for (size_t k = 0; k < positions.size(); k++) taken[positions[k]] = reordered[k];
  }

  // 当生僻模糊词（如 yaoshangxian → 瑶山乡）占住整段导致 librime 跳过造句时，
  // 用 wotype_system 尝试按音节切分成两段精确词，和首候选一起交 NNLM 打分，胜出则放到第 1 位。
  void maybe_recover_exact_sentence(vector<rime::an<rime::Candidate>> &taken) {
    if (taken.empty()) return;
    auto top = phrase_of(taken[0]);
    if (!top || sentence_of(taken[0])) return;
    if (top->entry().commit_count > 0 || top->entry().remaining_code_length > 0) return;
    int syls = 0;
    int top_mm = count_fuzzy_mismatches(top->preedit(), top->comment(), &syls);
    if (top_mm <= 0 || syls < 2 || syls > 6) return;

    auto *ctx = engine_->context();
    if (!ctx) return;
    size_t start = top->start(), end = top->end();
    const string &full_input = ctx->input();
    if (end > full_input.size() || start >= end) return;
    string seg_input = full_input.substr(start, end - start);

    // 用 preedit 里的空格算出每个音节在 seg_input 里的切分点
    vector<string> pre_syls = split_syllables(top->preedit(), false);
    if ((int)pre_syls.size() != syls) return;
    vector<size_t> cuts;
    size_t pos = 0;
    for (int i = 0; i < syls - 1; i++) {
      while (pos < seg_input.size() && (seg_input[pos] == '\'' || seg_input[pos] == ' ')) pos++;
      if (pos + pre_syls[i].size() > seg_input.size()) return;
      pos += pre_syls[i].size();
      while (pos < seg_input.size() && seg_input[pos] >= '7' && seg_input[pos] <= '9') pos++;
      if (pos < seg_input.size() && seg_input[pos] == '0') pos++;
      if (pos > 0 && pos < seg_input.size()) cuts.push_back(pos);
    }
    if (cuts.empty()) return;

    if (!sys_translator_) {
      auto *comp = rime::Translator::Require("script_translator");
      if (!comp) return;
      sys_translator_.reset(comp->Create(rime::Ticket(engine_, "wotype_system")));
    }
    if (!sys_translator_) return;

    auto query_best_exact = [&](const string &sub) -> rime::an<rime::Phrase> {
      rime::Segment seg(0, (int)sub.size());
      seg.tags.insert("abc");
      auto tr = sys_translator_->Query(sub, seg);
      if (!tr) return nullptr;
      rime::an<rime::Phrase> best;
      double best_w = -INFINITY;
      for (int n = 0; !tr->exhausted() && n < 24; n++, tr->Next()) {
        auto c = tr->Peek();
        if (!c || c->start() != 0 || c->end() != sub.size()) continue;
        auto p = phrase_of(c);
        if (!p || p->entry().remaining_code_length > 0) continue;
        if (count_fuzzy_mismatches(p->preedit(), p->comment()) != 0) continue;
        double w = p->weight();
        if (auto s = sentence_of(c)) {
          w = 0;
          for (const auto &e : s->components()) w += e.weight + word_bonus_;
        } else {
          w += word_bonus_;
        }
        if (!best || w > best_w) {
          best = p;
          best_w = w;
        }
      }
      return best;
    };

    struct Combo {
      string text;
      string comment;
      double lex;
      int mm;
    };
    vector<Combo> combos;
    // 第 0 项放原首候选（瑶山乡）做对照
    combos.push_back({top->text(), top->comment(), top->weight() + word_bonus_, top_mm});
    for (size_t cut : cuts) {
      string left_in = seg_input.substr(0, cut);
      string right_in = seg_input.substr(cut);
      auto lp = query_best_exact(left_in);
      auto rp = query_best_exact(right_in);
      if (!lp || !rp) continue;
      string text = lp->text() + rp->text();
      if (std::any_of(combos.begin(), combos.end(), [&](const Combo &c) { return c.text == text; })) continue;
      double lex = 0;
      if (auto ls = rime::As<rime::Sentence>(lp)) {
        for (const auto &e : ls->components()) lex += e.weight + word_bonus_;
      } else {
        lex += lp->weight() + word_bonus_;
      }
      if (auto rs = rime::As<rime::Sentence>(rp)) {
        for (const auto &e : rs->components()) lex += e.weight + word_bonus_;
      } else {
        lex += rp->weight() + word_bonus_;
      }
      combos.push_back({text, lp->comment() + " " + rp->comment(), lex, 0});
    }
    if (combos.size() < 2) return;

    std::lock_guard<std::mutex> lock(g_mutex);
    Model *m = model_for(path_);
    if (!m) return;
    vector<u32string> texts;
    texts.reserve(combos.size());
    for (const auto &c : combos) {
      u32string tokens;
      for (char32_t ch : decode(c.text))
        if (ch != U' ') tokens.push_back((char32_t)m->token(ch));
      texts.push_back(std::move(tokens));
    }
    vector<double> lm = m->score_many(texts);
    size_t best = 0;
    double best_score = -INFINITY;
    for (size_t k = 0; k < combos.size(); k++) {
      double score = lm[k] + beta_ * combos[k].lex + (k == 0 ? gamma_ : 0.0) - sentence_fuzzy_penalty_ * combos[k].mm;
      if (score > best_score) {
        best_score = score;
        best = k;
      }
    }
    if (best > 0) {
      auto cand = rime::New<rime::SimpleCandidate>("sentence", start, end, combos[best].text, combos[best].comment);
      cand->set_preedit(top->preedit());
      taken.insert(taken.begin(), cand);
    }
  }

  // 返回 taken 里要放在第一句、第二句位置的索引（不重排时都是原来的第一句；模糊音模式下第二句也避开带模糊失配的原首句）
  std::pair<size_t, size_t> pick(const vector<rime::an<rime::Candidate>> &taken, const vector<size_t> &sentence_at) {
    const size_t first = sentence_at[0];
    auto top = sentence_of(taken[first]);
    size_t syllables = 0;
    bool learned = false;
    for (const auto &e : top->components()) {
      syllables += e.code.size();
      learned = learned || e.commit_count > 0;
    }
    int min_syl = fuzzy_ ? std::min(min_syllables_, 3) : min_syllables_;
    string why;
    if (sentence_at.size() < 2) why = "一句";
    else if ((int)syllables < min_syl) why = "短";
    else if (learned) why = "有学到的词";
    if (!why.empty()) return {note(first, why), first};

    auto t0 = std::chrono::steady_clock::now();
    std::lock_guard<std::mutex> lock(g_mutex);
    Model *m = model_for(path_);
    if (!m) return {note(first, "模型没载入：" + g_error), first};
    vector<u32string> texts;
    for (size_t i : sentence_at) {
      u32string tokens;
      for (char32_t c : decode(sentence_of(taken[i])->text()))
        if (c != U' ') tokens.push_back((char32_t)m->token(c));
      texts.push_back(tokens);
    }
    vector<double> lm = m->score_many(texts);
    vector<int> mms(sentence_at.size(), 0);
    size_t best = 0;
    double best_score = -INFINITY;
    for (size_t k = 0; k < sentence_at.size(); k++) {
      auto s = sentence_of(taken[sentence_at[k]]);
      double lex = 0;
      for (const auto &e : s->components()) lex += e.weight + word_bonus_;
      int mm = fuzzy_ ? count_fuzzy_mismatches(s->preedit(), s->comment()) : 0;
      mms[k] = mm;
      double score = lm[k] + beta_ * lex + (k == 0 ? gamma_ : 0.0) - sentence_fuzzy_penalty_ * mm;
      if (score > best_score) {
        best_score = score;
        best = k;
      }
    }
    size_t fallback = first;
    if (fuzzy_ && mms[0] > 0) {
      // 原首句本身含模糊音时，备选位优先留给词库序第一条精确整句（且不同于 best）
      for (size_t k = 0; k < sentence_at.size(); k++) {
        if (k != best && mms[k] == 0) {
          fallback = sentence_at[k];
          break;
        }
      }
    }
    if (debug_) {
      double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
      char buf[96];
      snprintf(buf, sizeof buf, "%zu 句，选第 %zu 句，%.1f ms", sentence_at.size(), best + 1, ms);
      engine_->context()->set_property("wotype_nnlm", buf);
    }
    return {sentence_at[best], fallback};
  }

  size_t note(size_t first, const string &why) {
    if (debug_) engine_->context()->set_property("wotype_nnlm", "不重排：" + why);
    return first;
  }

  string path_;
  double beta_ = 0.5, gamma_ = 1.0, word_bonus_ = -2.4764;
  int min_syllables_ = 3;
  bool fuzzy_ = false;
  double sentence_fuzzy_penalty_ = 3.0;
  double phrase_fuzzy_penalty_ = 3.0;
  double single_fuzzy_penalty_ = 4.5;
  bool debug_ = false;
  rime::the<rime::Translator> sys_translator_;
};

}  // namespace wotype_nnlm

static void rime_wotype_nnlm_initialize() {
  rime::Registry::instance().Register("wotype_nnlm_filter", new rime::Component<wotype_nnlm::NnlmFilter>);
}

// librime 结束（切到别的引擎）时放掉模型（约 17 MB 权重 + 缓存）
static void rime_wotype_nnlm_finalize() {
  std::lock_guard<std::mutex> lock(wotype_nnlm::g_mutex);
  wotype_nnlm::g_model.reset();
  wotype_nnlm::g_model_path.clear();
}

RIME_REGISTER_MODULE(wotype_nnlm)
