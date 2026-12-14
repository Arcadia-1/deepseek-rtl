# DeepSeek-V4.1-Flash-1214 推理硬件依据

核对日期为 2026 年 12 月 14 日。本文把“最新”限定为 DeepSeek 正式发布且可取得配置、权重和推理实现的通用模型。

## 版本与来源

[12 月 14 日官方公告][release]直接链接了 **DeepSeek-V4.1-Flash-1214** 的[权重仓库][repo]。[官方更新日志][log]说明它接替 1017 版，在线调用仍使用 `deepseek-flash`。[DeepSeek 官方账号的模型清单][models]按仓库创建时间倒序也将 1214 排在首位。仓库创建于 12 月 12 日，发布日期以公告为准。核对时未见更新的公开通用模型。API 别名会随服务升级，离线复现使用以下仓库版本。

| 核对对象 | Hugging Face 固定版本 |
| --- | --- |
| [1214 更新版][repo] | `1589ebaad349c28fa53ee02584ff0b48c1728522` |
| [1017 更新版][prev] | `08c8657f02291e11b6f6b63e0e16014f8e748518` |
| [V4.1 Flash 初版][base] | `314113f8a7dadb388215396ba5fbee2c610a04d6` |

三个版本的 [config.json][config]、[inference/config.json][args]、[model.py][model]、[kernel.py][kernel] 和 [convert.py][convert] 分别做了逐文件 SHA-256 比对，五项在三个版本间均相同。该比较限定于列出的文件，不推断权重相同。[1214 模型卡][card]说明代码与模型权重采用 MIT 许可，附有[转换和推理说明][run]。

[系列原始模型卡][basecard]所列规模为 552B 主干参数，另有约 196B Engram 条件存储参数。模型采用 20 层因果编码器和 20 层解码器，原始模型卡列出的每 token 激活参数约为预填充 8B、解码 16B。这些数字用于体系结构背景，更多细节见[系列技术报告][report]。1214 权重的[索引][idx]记录 48 个分片，`metadata.total_size` 为 510,286,023,000 字节，约 510.3 GB。该值是张量数据总量，不含推理时 KV 缓存和中间张量。

## 主干解码时的计算图

下表取自 1214 的[模型配置][config]与[推理配置][args]。应按这两个文件实例化。直接使用 [ModelArgs 的小模型默认值][defaults]会得到不同的网络。

| 部分 | 配置和硬件含义 |
| --- | --- |
| 文本主干 | 40 层，词表 129,280，隐藏宽度 5,120，最大位置数 1,048,576。每层含 MoE，[Block 构造函数][block]还包含归一化和多路残差混合。 |
| 主干 MoE | 384 个路由专家中选择 6 个，每 token 额外运行 1 个共享专家。路由专家编号为 0 至 383，需至少 9 位。中间宽度 2,304。[DSpark 分支][moeconf]另用 128 选 3。 |
| 注意力 | 64 个查询头，单头 512 维，RoPE 占 64 维，1 个 KV 头。局部窗口长 128。启用压缩时，索引器额外选至多 512 个压缩位置。压缩 KV 来源层为 2、8、14、20，层号从 0 起算，多个层复用缓存和索引。[注意力实现][attn] |
| 其他路径 | 第 1、14 层启用 Engram，残差流倍数为 4。视觉编码器 32 层，DSpark 另有 3 个预测层。官方[最小推理实现][run]覆盖这些前向路径，其生成示例使用自回归采样。 |

### 路由和专家的运算次序

按 [Gate.forward][gate] 和 [Expert.forward、MoE.forward][expert]，对进入 MoE 的单个 token 向量 `x` 有以下步骤。

1. 以 FP32 计算门控线性投影，默认门控温度为 1。第 i 项分值为 `s_i = sqrt(softplus(logit_i))`。使用 `s_i + bias_i` 选择最大的 6 项。图像区域可切换到 `bias_vl`。官方代码调用 `torch.topk`，没有单独指定同分专家的优先级。
2. 设入选集合为 S。专家系数为 `α_i = 1.5 × s_i / (Σ_{j∈S} s_j + 1e-20)`。偏置只影响入选集合。若硬件将偏置加进归一化分子，输出就会偏离参考实现。
3. 每个路由专家计算 `g = min(W1·x, 10)`、`u = clip(W3·x, −10, 10)`。只有 `u` 有下界。计算 `h = α_i × SiLU(g) × u`，转换回输入类型后再做 `W2·h`。量化和舍入使得将系数移到 W2 之后可能改变结果。
4. 共享专家使用相同的激活函数和限幅，省去系数乘法。路由结果以 FP32 汇加，跨设备分片时先归约，再加共享专家输出并转换回输入类型。

### 量化和数据布局

[Linear 与 linear][linear]、[分组常量][groups]以及[激活量化核][act]规定了实际使用的分组长度。部分底层函数默认参数是 128，调用点明确传入 32。设输入宽度为 K、输出宽度为 N，权重逻辑形状为 `[N,K]`。

| 对象 | 编码与比例因子 | 原始证据 |
| --- | --- | --- |
| 送入量化投影的激活 | E4M3FN，每行沿 K 每 32 项动态量化。设 `a = max(max(abs(x)), 1e−4)`，比例因子为 `2^ceil(log2(a / 448))`，先除比例因子再限幅至 ±448 并转 FP8。 | [act_quant_kernel][act] |
| 路由专家 W1、W2、W3 | E2M1，每行沿 K 每 32 项共用一个 UE8M0。每字节先读低半字节，再读高半字节。0 至 7 表示 0、0.5、1、1.5、2、3、4、6，8 至 15 为对应负值。 | [转换表与解包代码][convert]、[混合精度核][gemm] |
| 共享专家 W1、W2、W3 | E4M3FN，每个 32 行 × 32 列权重块共用一个 UE8M0。路由门控矩阵另以 BF16 存储，校正偏置为 FP32。 | [专家实例化][expert]、[权重形状][linear]、[第 3 分片][shard] |
| 压缩 KV | 参考实现另对每 16 项使用 FP4 与 E4M3 比例因子，区别于专家矩阵。 | [压缩 KV 路径][kv] |

按 [OCP MX 规范][mx] 和 [ml_dtypes 定义][types]，UE8M0 原始字节 e 为 0 至 254 时表示 `2^(e−127)`，255 为 NaN。E4M3FN 的 0x7F、0xFF 为 NaN，最大有限值为 448。只有对有限输入，才能直接使用下式计算一行数学点积。

```text
y[n] = Σ_b (scale_x[b] × scale_w[n,b] × Σ_{k=0..31} xq[32b+k] × wq[n,32b+k])
```

共享专家将 `scale_w[n,b]` 改为 `scale_w[floor(n/32),b]`。[官方混合精度核][gemm]针对每个 K 块做乘累加，再乘两个比例因子并以 FP32 累加。输出跟随 [generate.py 默认的 BF16][dtype]。芯片采用不同舍入、截断或累加格式时，需独立说明精度和例外处理。

## 从权重文件核对接口

按[权重索引][idx]，`layers.0.ffn` 位于 [model-00003-of-00048.safetensors][shard]。针对固定版本，以 HTTP Range 读取前 8 字节得到小端头长 259,112，读取其后的 JSON 即得到下表。所有 `data_offsets` 相对文件第 259,120 字节起算，偏移量从 0 开始。

| `layers.0.ffn.` 后的名称 | 权重存储类型、形状 | 比例因子类型、形状 |
| --- | --- | --- |
| `experts.0.w1`、`experts.0.w3` | I8 [2304, 2560]，每字节有两个 FP4 | F8_E8M0 [2304, 160] |
| `experts.0.w2` | I8 [5120, 1152]，每字节有两个 FP4 | F8_E8M0 [5120, 72] |
| `shared_experts.w1`、`shared_experts.w3` | F8_E4M3 [2304, 5120] | F8_E8M0 [72, 160] |
| `shared_experts.w2` | F8_E4M3 [5120, 2304] | F8_E8M0 [160, 72] |
| `gate.weight` | BF16 [384, 5120] | 无 |
| `gate.bias`、`gate.bias_vl` | F32 [384] | 无 |

以下是抽取并校验过的真实张量片段。字节区间为文件绝对位置，两端均包含。下面的命令只读第一项并打印其哈希，限制返回体的大小以避免下载完整分片。

```sh
url=https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/resolve/1589ebaad349c28fa53ee02584ff0b48c1728522/model-00003-of-00048.safetensors
curl -fsSL --range 620689928-620692487 --max-filesize 1048576 "$url" | shasum -a 256
```

| 第 0 个路由专家的第 0 行 | 文件区间 | SHA-256 |
| --- | --- | --- |
| `w1.weight` | 620689928–620692487 | `ed54837b978deab047238f59e608f1714321d5ccfaa42c75ac4aca0786a26299` |
| `w1.scale` | 33977096–33977255 | `f5b52e6c2eca9c9d8fba4fcd4ed49d4d8c1f2dcf359cfce06eb4ee6988752df0` |
| `w2.weight` | 626588168–626589319 | `c258dac5040d3342781d0dbae9958c44ba5785e1c3110803a9ba7602e87b355e` |
| `w2.scale` | 34345736–34345807 | `f46007ebb6d6e348dae1dcc827a858aa3f437636c284742ded7cf9e4bd074bca` |

## 由尺寸推算的硬件开销

模型形状、分组和编码来自上述配置、代码及分片头。下面是单 token 解码的算术估计，假设所有选中的矩阵权重各读取一次，无跨 token 复用。仅统计专家三次投影，排除门控网络、激活读写、注意力、互连和访存对齐开销。

- W1、W3 每个输出行各有 160 个 32 项块，W2 为 72 个块。一个专家需要 `P = 3 × 5120 × 2304 = 35,389,440` 次乘加。
- 一个路由专家矩阵组及比例因子占 `P/2 + P/32 = 18,800,640` 字节。共享专家占 `P + P/1024 = 35,424,000` 字节。
- 一层 6 个路由专家加 1 个共享专家共 247,726,080 次乘加、148,227,840 字节。40 层合计约 9.91G 次乘加、5.93 GB 权重及比例因子。若目标为每秒 10 个解码 token，仅这部分流量就约为 59.3 GB/s。

这些量为数据通路和存储系统选型提供依据。单行或单层 RTL 的仿真无法据此给出整模型实测速度、功耗或生成质量。

[release]: https://api-docs.deepseek.com/zh-cn/news/news261214/
[log]: https://api-docs.deepseek.com/zh-cn/updates/
[models]: https://huggingface.co/api/models?author=deepseek-ai&sort=createdAt&direction=-1&limit=10
[repo]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/tree/1589ebaad349c28fa53ee02584ff0b48c1728522
[prev]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1017/tree/08c8657f02291e11b6f6b63e0e16014f8e748518
[base]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash/tree/314113f8a7dadb388215396ba5fbee2c610a04d6
[basecard]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash/blob/314113f8a7dadb388215396ba5fbee2c610a04d6/README.md#L45-L51
[report]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash/blob/314113f8a7dadb388215396ba5fbee2c610a04d6/DeepSeek_V41_Tech_Report.pdf
[mx]: https://www.opencompute.org/documents/ocp-microscaling-formats-mx-v1-0-spec-final-pdf/
[types]: https://github.com/jax-ml/ml_dtypes#float8_e8m0fnu
[card]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/README.md
[idx]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/model.safetensors.index.json
[config]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/config.json
[args]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/config.json
[model]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py
[kernel]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/kernel.py
[convert]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/convert.py#L13-L34
[run]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/README.md
[defaults]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L57-L75
[block]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L930-L957
[moeconf]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L142-L149
[attn]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L614-L662
[gate]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L794-L829
[expert]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L832-L906
[linear]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L181-L242
[groups]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L27-L30
[act]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/kernel.py#L41-L95
[gemm]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/kernel.py#L478-L591
[kv]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/model.py#L740-L764
[dtype]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/inference/generate.py#L120
[shard]: https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash-1214/blob/1589ebaad349c28fa53ee02584ff0b48c1728522/model-00003-of-00048.safetensors
