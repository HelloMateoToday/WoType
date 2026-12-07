// WowType 的整句增强模型（字级 GPT-2，WTNN 格式）的推理。
//
// 照 WowType 的 core/src/nnlm.rs（MIT OR Apache-2.0，https://github.com/Gloridust/WowType）改写成 C++，只读 WTNN 版本 1：
//   b"WTNN"、u32 版本 1、u32 说明长度 + UTF-8 说明、u32 词表大小 V、u32 字数 N、N 组 (u32 码位, u32 编号)、
//   float16 权重：wte[V*D]、wpe[512*D]、每层 ln1_g ln1_b attn_w[3D*D] attn_b[3D] proj_w[D*D] proj_b
//   ln2_g ln2_b fc_w[FF*D] fc_b[FF] out_w[D*FF] out_b、最后 lnf_g lnf_b。矩阵按 [输出, 输入] 行存，小端。
// 3 层，宽 256，4 头，前馈 1024，最多 512 个位置，LayerNorm 在前（eps 1e-5），GELU 用 tanh 近似，输出层和字向量共用。
// 编号 1 = <unk>，2 = <s>。说明的第一行是 `wowtype-data: nnlm.bin <版本> <来源>`。
//
// 性能优化：
// - 用整数 Trie 节点 + 连续 KV/Y 内存池替代 unordered_map<u32string, State>，消除每次查前缀的堆分配与字符串哈希；
// - 全词表 Softmax（vvexpf + vDSP_sve）、GELU（vvtanhf）、LayerNorm、Attention 加权全部走 Accelerate 向量化；
// - 复用临时演算缓冲区，按键热路径零临时堆分配。

#ifndef WOTYPE_NNLM_MODEL_H_
#define WOTYPE_NNLM_MODEL_H_

#ifndef ACCELERATE_NEW_LAPACK
#define ACCELERATE_NEW_LAPACK  // 新的 CBLAS 头文件（旧的从 macOS 13.3 起弃用）
#endif
#include <Accelerate/Accelerate.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace wotype_nnlm {

constexpr int kD = 256, kHeads = 4, kHeadDim = 64, kFF = 1024, kMaxPos = 512, kLayers = 3;
constexpr int kUnk = 1, kBos = 2;
constexpr size_t kKVStride = (size_t)kLayers * 2 * kD;

class Model {
 public:
  // 读不了时返回 nullptr，error 里写原因
  static std::unique_ptr<Model> Load(const std::string &path, std::string *error) {
    std::ifstream in(path, std::ios::binary);
    if (!in) return fail(error, "打不开 " + path);
    std::vector<uint8_t> data((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    std::unique_ptr<Model> m(new Model);
    size_t at = 0;
    uint32_t v;
    auto u32 = [&](uint32_t *out) {
      if (at + 4 > data.size()) return false;
      *out = data[at] | data[at + 1] << 8 | data[at + 2] << 16 | (uint32_t)data[at + 3] << 24;
      at += 4;
      return true;
    };
    if (data.size() < 12 || memcmp(data.data(), "WTNN", 4) != 0) return fail(error, "不是 WTNN 文件");
    at = 4;
    if (!u32(&v) || v != 1) return fail(error, "WTNN 版本不认识");
    uint32_t meta_len;
    if (!u32(&meta_len) || at + meta_len > data.size()) return fail(error, "WTNN 说明越界");
    m->meta_.assign((const char *)data.data() + at, meta_len);
    at += meta_len;
    uint32_t vocab_size, n;
    if (!u32(&vocab_size) || !u32(&n) || vocab_size < 1000 || vocab_size >= 65536 || n > vocab_size)
      return fail(error, "WTNN 词表大小不对");
    m->v_ = (int)vocab_size;
    m->vocab_.reserve(n * 2);
    for (uint32_t i = 0; i < n; i++) {
      uint32_t cp, id;
      if (!u32(&cp) || !u32(&id) || id >= vocab_size) return fail(error, "WTNN 字表不对");
      m->vocab_[(char32_t)cp] = (int)id;
    }
    bool ok = true;
    auto take = [&](std::vector<float> &out, size_t len) {
      if (!ok || at + 2 * len > data.size()) {
        ok = false;
        return;
      }
      out.resize(len);
      for (size_t i = 0; i < len; i++) out[i] = half(data[at + 2 * i] | data[at + 2 * i + 1] << 8);
      at += 2 * len;
    };
    take(m->wte_, (size_t)m->v_ * kD);
    take(m->wpe_, (size_t)kMaxPos * kD);
    m->layers_.resize(kLayers);
    for (auto &l : m->layers_) {
      take(l.ln1_g, kD), take(l.ln1_b, kD), take(l.attn_w, 3 * kD * kD), take(l.attn_b, 3 * kD);
      take(l.proj_w, kD * kD), take(l.proj_b, kD), take(l.ln2_g, kD), take(l.ln2_b, kD);
      take(l.fc_w, kFF * kD), take(l.fc_b, kFF), take(l.out_w, kD * kFF), take(l.out_b, kD);
    }
    take(m->lnf_g_, kD);
    take(m->lnf_b_, kD);
    if (!ok) return fail(error, "WTNN 权重不完整");
    for (float x : m->wte_)
      if (!std::isfinite(x)) return fail(error, "WTNN 权重里有非有限数");
    // 0 号占位为虚拟根节点
    m->nodes_.push_back({0, 0, -1, 0.0f, 0, true});
    m->kv_slab_.resize(kKVStride);
    m->y_slab_.resize(kD);
    m->exp_buf_.resize(m->v_);
    return m;
  }

  // 说明的第一行里的版本（`wowtype-data: nnlm.bin <版本> <来源>`）；没有是空
  std::string version() const {
    std::string line = meta_.substr(0, meta_.find('\n'));
    const std::string mark = "wowtype-data: nnlm.bin ";
    if (line.compare(0, mark.size(), mark) != 0) return "";
    line = line.substr(mark.size());
    return line.substr(0, line.find(' '));
  }

  int token(char32_t c) const {
    auto it = vocab_.find(c);
    return it == vocab_.end() ? kUnk : it->second;
  }

  // 每句的 log P(句子 | <s>)（自然对数，逐字相加）。tokens 不含 <s>
  std::vector<double> score_many(const std::vector<std::u32string> &sentences) {
    clock_++;
    // 为每个句子规划在 Trie 里的路径（只需算到倒数第二个字，最后一个字直接用前一个节点的 y 和 lse）
    std::vector<std::vector<int32_t>> paths(sentences.size());
    std::vector<int32_t> todo;
    todo.reserve(sentences.size() * 8);

    for (size_t s = 0; s < sentences.size(); s++) {
      const auto &sent = sentences[s];
      size_t prefix_len = std::min<size_t>(sent.size(), (size_t)(kMaxPos - 1));
      if (prefix_len == 0) continue;
      auto &path = paths[s];
      path.reserve(prefix_len);
      int32_t parent = 0;
      for (size_t i = 0; i < prefix_len; i++) {
        int32_t tok = (i == 0) ? kBos : std::min<int>((int)sent[i - 1], v_ - 1);
        uint64_t key = edge_key(parent, tok);
        auto it = edges_.find(key);
        int32_t id;
        if (it != edges_.end()) {
          id = it->second;
          nodes_[id].used = clock_;
        } else {
          id = alloc_node(parent, tok, (int16_t)i);
          edges_[key] = id;
          todo.push_back(id);
        }
        path.push_back(id);
        parent = id;
      }
    }

    if (!todo.empty()) {
      // 按 pos（深度）分层批算：保证每个节点的父节点都先算完
      std::stable_sort(todo.begin(), todo.end(), [this](int32_t a, int32_t b) {
        return nodes_[a].pos < nodes_[b].pos;
      });
      for (size_t at = 0; at < todo.size();) {
        int16_t pos = nodes_[todo[at]].pos;
        size_t next = at + 1;
        while (next < todo.size() && nodes_[todo[next]].pos == pos) next++;
        step_many(todo, at, next, pos);
        at = next;
      }
    }

    std::vector<double> out(sentences.size(), 0.0);
    for (size_t s = 0; s < sentences.size(); s++) {
      const auto &sent = sentences[s];
      const auto &path = paths[s];
      double total = 0.0;
      for (size_t i = 0; i < path.size(); i++) {
        int32_t id = path[i];
        int tok = std::min<int>((int)sent[i], v_ - 1);
        total += dot(&wte_[(size_t)tok * kD], &y_slab_[(size_t)id * kD], kD) - nodes_[id].lse;
      }
      out[s] = total;
    }

    if (live_count_ > kCacheCap) evict();
    return out;
  }

 private:
  struct Layer {
    std::vector<float> ln1_g, ln1_b, attn_w, attn_b, proj_w, proj_b, ln2_g, ln2_b, fc_w, fc_b, out_w, out_b;
  };

  struct Node {
    int32_t parent = 0;
    int32_t token = 0;
    int16_t pos = 0;
    float lse = 0.0f;
    uint64_t used = 0;
    bool alive = false;
  };

  // 每个节点约 7 KB（KV + Y）；4000 个约 28 MB
  static constexpr size_t kCacheCap = 4000;

  static uint64_t edge_key(int32_t parent, int32_t tok) {
    return ((uint64_t)(uint32_t)parent << 32) | (uint32_t)tok;
  }

  int32_t alloc_node(int32_t parent, int32_t tok, int16_t pos) {
    int32_t id;
    if (!free_list_.empty()) {
      id = free_list_.back();
      free_list_.pop_back();
    } else {
      id = (int32_t)nodes_.size();
      nodes_.push_back({});
      kv_slab_.resize(nodes_.size() * kKVStride);
      y_slab_.resize(nodes_.size() * kD);
    }
    nodes_[id] = {parent, tok, pos, 0.0f, clock_, true};
    live_count_++;
    return id;
  }

  static std::unique_ptr<Model> fail(std::string *error, const std::string &why) {
    if (error) *error = why;
    return nullptr;
  }

  static float half(uint16_t h) {
    uint32_t sign = (uint32_t)(h & 0x8000) << 16, exp = (h >> 10) & 0x1f, mant = h & 0x3ff, bits;
    if (exp == 0) {
      if (mant == 0) {
        bits = sign;
      } else {  // 非规格化数
        exp = 127 - 15 + 1;
        while (!(mant & 0x400)) {
          mant <<= 1;
          exp--;
        }
        bits = sign | exp << 23 | (mant & 0x3ff) << 13;
      }
    } else if (exp == 31) {
      bits = sign | 0x7f800000 | mant << 13;
    } else {
      bits = sign | (exp + 127 - 15) << 23 | mant << 13;
    }
    float f;
    memcpy(&f, &bits, 4);
    return f;
  }

  static float dot(const float *a, const float *b, int n) {
    float s = 0;
    vDSP_dotpr(a, 1, b, 1, &s, n);
    return s;
  }

  static void layer_norm(const float *x, const float *g, const float *b, float *out) {
    float mean = 0.0f;
    vDSP_meanv(x, 1, &mean, kD);
    float neg_mean = -mean;
    vDSP_vsadd(x, 1, &neg_mean, out, 1, kD);
    float sq = 0.0f;
    vDSP_svesq(out, 1, &sq, kD);
    float inv = 1.0f / std::sqrt(sq / (float)kD + 1e-5f);
    vDSP_vsmul(out, 1, &inv, out, 1, kD);
    vDSP_vma(out, 1, g, 1, b, 1, out, 1, kD);
  }

  void gelu_inplace(float *h, int n) {
    if ((int)gelu_buf_.size() < n) gelu_buf_.resize(n);
    constexpr float kSqrt2OverPi = 0.7978845608f;
    constexpr float kCoeff = 0.044715f;
    for (int i = 0; i < n; i++) {
      float v = h[i];
      gelu_buf_[i] = kSqrt2OverPi * (v + kCoeff * v * v * v);
    }
    int count = n;
    vvtanhf(gelu_buf_.data(), gelu_buf_.data(), &count);
    for (int i = 0; i < n; i++) {
      h[i] = 0.5f * h[i] * (1.0f + gelu_buf_[i]);
    }
  }

  // out[k×rows] = (add ? out : 0) + x[k×cols] · W[rows×cols]ᵀ + bias
  static void matmul(const float *x, int k, const std::vector<float> &w, const std::vector<float> &bias, int rows, int cols,
                     float *out, bool add) {
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, k, rows, cols, 1.0f, x, cols, w.data(), cols, add ? 1.0f : 0.0f, out,
                rows);
    for (int b = 0; b < k; b++) vDSP_vadd(out + (size_t)b * rows, 1, bias.data(), 1, out + (size_t)b * rows, 1, rows);
  }

  // todo[from, to) 都处于同一深度 pos：批算这一步并写入 KV/Y 池
  void step_many(const std::vector<int32_t> &todo, size_t from, size_t to, int pos) {
    const int k = (int)(to - from);
    const size_t kd = (size_t)k * kD;
    const size_t k3d = (size_t)k * 3 * kD;
    const size_t kff = (size_t)k * kFF;
    const size_t kv_out = (size_t)k * v_;
    if (x_.size() < kd) x_.resize(kd);
    if (a_.size() < kd) a_.resize(kd);
    if (qkv_.size() < k3d) qkv_.resize(k3d);
    if (o_.size() < kd) o_.resize(kd);
    if (h_.size() < kff) h_.resize(kff);
    if (y_.size() < kd) y_.resize(kd);
    if (logits_.size() < kv_out) logits_.resize(kv_out);
    if ((int)scores_.size() < pos + 1) scores_.resize(pos + 1);
    past_ids_.resize((size_t)k * (size_t)pos);

    const float *wpe_pos = &wpe_[(size_t)pos * kD];
    for (int b = 0; b < k; b++) {
      int32_t id = todo[from + b];
      int tok = nodes_[id].token;
      vDSP_vadd(&wte_[(size_t)tok * kD], 1, wpe_pos, 1, &x_[(size_t)b * kD], 1, kD);
      // 沿父指针收集祖先节点 id（从 0..pos-1），零哈希查找
      int32_t p = nodes_[id].parent;
      for (int j = pos - 1; j >= 0; j--) {
        past_ids_[(size_t)b * (size_t)pos + (size_t)j] = p;
        p = nodes_[p].parent;
      }
    }

    for (int l = 0; l < kLayers; l++) {
      const Layer &ly = layers_[l];
      for (int b = 0; b < k; b++) layer_norm(&x_[(size_t)b * kD], ly.ln1_g.data(), ly.ln1_b.data(), &a_[(size_t)b * kD]);
      matmul(a_.data(), k, ly.attn_w, ly.attn_b, 3 * kD, kD, qkv_.data(), false);
      const size_t k_off = (size_t)(l * 2) * kD;
      const size_t v_off = (size_t)(l * 2 + 1) * kD;
      for (int b = 0; b < k; b++) {
        int32_t id = todo[from + b];
        const float *q = &qkv_[(size_t)b * 3 * kD], *key = q + kD, *val = q + 2 * kD;
        float *kv = &kv_slab_[(size_t)id * kKVStride];
        memcpy(kv + k_off, key, kD * sizeof(float));
        memcpy(kv + v_off, val, kD * sizeof(float));
        float *ob = &o_[(size_t)b * kD];
        const int32_t *pb = (pos > 0) ? &past_ids_[(size_t)b * (size_t)pos] : nullptr;
        const int slen = pos + 1;
        for (int head = 0; head < kHeads; head++) {
          const int r = head * kHeadDim;
          for (int j = 0; j < pos; j++) {
            const float *pk = &kv_slab_[(size_t)pb[j] * kKVStride + k_off + r];
            scores_[j] = dot(q + r, pk, kHeadDim) * 0.125f;
          }
          scores_[pos] = dot(q + r, key + r, kHeadDim) * 0.125f;
          float mx = -INFINITY;
          vDSP_maxv(scores_.data(), 1, &mx, slen);
          float neg_mx = -mx;
          vDSP_vsadd(scores_.data(), 1, &neg_mx, scores_.data(), 1, slen);
          int sn = slen;
          vvexpf(scores_.data(), scores_.data(), &sn);
          float sum = 0.0f;
          vDSP_sve(scores_.data(), 1, &sum, slen);
          float inv_sum = 1.0f / sum;
          float *oh = ob + r;
          memset(oh, 0, kHeadDim * sizeof(float));
          for (int j = 0; j < pos; j++) {
            float w = scores_[j] * inv_sum;
            const float *pv = &kv_slab_[(size_t)pb[j] * kKVStride + v_off + r];
            vDSP_vsma(pv, 1, &w, oh, 1, oh, 1, kHeadDim);
          }
          float w = scores_[pos] * inv_sum;
          vDSP_vsma(val + r, 1, &w, oh, 1, oh, 1, kHeadDim);
        }
      }
      matmul(o_.data(), k, ly.proj_w, ly.proj_b, kD, kD, x_.data(), true);
      for (int b = 0; b < k; b++) layer_norm(&x_[(size_t)b * kD], ly.ln2_g.data(), ly.ln2_b.data(), &a_[(size_t)b * kD]);
      matmul(a_.data(), k, ly.fc_w, ly.fc_b, kFF, kD, h_.data(), false);
      gelu_inplace(h_.data(), k * kFF);
      matmul(h_.data(), k, ly.out_w, ly.out_b, kD, kFF, x_.data(), true);
    }

    // y 和全词表的 log-sum-exp（Accelerate vvexpf + vDSP_sve 向量化）
    for (int b = 0; b < k; b++) layer_norm(&x_[(size_t)b * kD], lnf_g_.data(), lnf_b_.data(), &y_[(size_t)b * kD]);
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, k, v_, kD, 1.0f, y_.data(), kD, wte_.data(), kD, 0.0f, logits_.data(),
                v_);
    int vn = v_;
    for (int b = 0; b < k; b++) {
      int32_t id = todo[from + b];
      const float *row = &logits_[(size_t)b * v_];
      float mx = -INFINITY;
      vDSP_maxv(row, 1, &mx, v_);
      float neg_mx = -mx;
      vDSP_vsadd(row, 1, &neg_mx, exp_buf_.data(), 1, v_);
      vvexpf(exp_buf_.data(), exp_buf_.data(), &vn);
      float sum = 0.0f;
      vDSP_sve(exp_buf_.data(), 1, &sum, v_);
      memcpy(&y_slab_[(size_t)id * kD], &y_[(size_t)b * kD], kD * sizeof(float));
      nodes_[id].lse = mx + std::log(sum);
    }
  }

  // 清掉最久没用的一半（向上传播子孙的 used，保证留下的节点其父链完整）
  void evict() {
    std::vector<int32_t> alive;
    alive.reserve(live_count_);
    for (size_t i = 1; i < nodes_.size(); i++) {
      if (nodes_[i].alive) alive.push_back((int32_t)i);
    }
    if (alive.empty()) return;
    // 按深度从深到浅把子孙的最新使用时间传给父节点
    std::sort(alive.begin(), alive.end(), [this](int32_t a, int32_t b) { return nodes_[a].pos > nodes_[b].pos; });
    for (int32_t id : alive) {
      int32_t p = nodes_[id].parent;
      if (p > 0 && nodes_[id].used > nodes_[p].used) nodes_[p].used = nodes_[id].used;
    }
    std::vector<uint64_t> ages;
    ages.reserve(alive.size());
    for (int32_t id : alive) ages.push_back(nodes_[id].used);
    std::nth_element(ages.begin(), ages.begin() + ages.size() / 2, ages.end());
    uint64_t cut = ages[ages.size() / 2];
    for (int32_t id : alive) {
      // 保留根节点直接挂着的 <s>，避免每次清空重算
      if (nodes_[id].pos == 0) continue;
      if (nodes_[id].used <= cut) {
        edges_.erase(edge_key(nodes_[id].parent, nodes_[id].token));
        nodes_[id].alive = false;
        free_list_.push_back(id);
        live_count_--;
      }
    }
  }

  std::string meta_;
  std::unordered_map<char32_t, int> vocab_;
  int v_ = 0;
  std::vector<float> wte_, wpe_, lnf_g_, lnf_b_;
  std::vector<Layer> layers_;

  // Trie 节点池与平铺 KV/Y 缓存
  std::vector<Node> nodes_;
  std::vector<float> kv_slab_, y_slab_;
  std::unordered_map<uint64_t, int32_t> edges_;
  std::vector<int32_t> free_list_;
  size_t live_count_ = 0;
  uint64_t clock_ = 0;

  // 复用的临时缓冲区
  std::vector<float> x_, a_, qkv_, o_, h_, y_, logits_, exp_buf_, gelu_buf_, scores_;
  std::vector<int32_t> past_ids_;
};

}  // namespace wotype_nnlm

#endif  // WOTYPE_NNLM_MODEL_H_
