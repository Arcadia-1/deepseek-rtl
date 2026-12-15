# ds_moe 顶层协议

所有端口在 clk 上升沿采样。rst_n 是低有效同步复位，复位中不计传输，至少维持一个上升沿。复位可取消半途的任务，调用方同时丢弃旧的数据流。一次只处理一个 token。每个通道在 valid 和 ready 同时为高时传输，等待期间源保持 valid 和负载。没有最小供数速率。

|方向|信号|一次事务中的顺序|
|---|---|---|
|输入|cmd_valid, cmd_ready, hidden_blocks[7:0], ffn_blocks[7:0]|一个命令，H=32×hidden_blocks，F=32×ffn_blocks。正式尺寸 160、72。合法范围分别为 1…160、1…72|
|输入|in_valid, in_ready, in_data[63:0], in_scale[7:0]|先送 384 个分数对，按专家 ID 0…383 排列。高 32 位为有符号 Q16.16 校正偏置，低 32 位为无符号 Q16.16 原始分，scale 忽略|
|输入|同一输入流|H/8 拍激活，每拍 8 个 E4M3FN，低字节在先，UE8M0 比例每 4 拍相同|
|输出|req_valid, req_ready, req_id[8:0], req_alpha[15:0]|依次请求 6 个路由专家，再请求 384 号共享专家。权重系数为无符号 Q1.15。每次握手后再送该专家的矩阵|
|输入|同一输入流|逐行交错 W1[0,:]、W3[0,:]、…、W1[F-1,:]、W3[F-1,:]，最后按行送 W2[H,F]。每拍 8 个权重，路由用 E2M1 自低半字节起打包在低 32 位，共享用 E4M3FN 占满 64 位。每 4 拍同一个 UE8M0，外部重复发送，共享的比例还需按 32 行展开|
|输出|out_valid, out_ready, out_data[63:0]|最后一个专家 W2 结果全部写回后按行读出 H 个有符号结果，真实值为整数乘 2⁻²⁴。输出允许反压|
|输出|done, error[3:0]|最后一个输出被接收后 done 脉冲一周期。错误保持到下一个命令或复位，非零时整笔结果作废。bit 0 非法尺寸，直接结束。bit 1 非有限数或比例。bit 2 同一块的比例不一致或两指数之和大于 5。bit 3 选中原始分之和为零|

独立使用上表协议时令 `host_gate=1`、`x_we=0`。原生前端令 `host_gate=0`，通过 `x_we/x_wa/x_wd` 直接写入同一份量化输入存储器，384 个分数之后跳过 LOAD。`routed` 指示正在接收路由专家的权重。

主机完成门控矩阵乘法和 sqrt(softplus(logit)) 并按 token 类型选偏置。RTL 按分数加偏置降序选 6 个，同分时 ID 小者在前。归一化只使用原始分。主机必须按请求 ID 提供权重，流中没有校验矩阵身份的标签。每个专家需要 3HF/8 拍。允许提前拉高下一拍 valid，但禁止跳过任何握手。

# ds_chip 实际芯片顶层

顶层沿用上述协议，增加与命令一同锁存的 host_gate，以及 out_bf16[15:0]，error 扩为 5 位。

- host_gate=0 为主测试路径。命令后先送 H 拍 BF16 输入，每拍位 15…0 一个元素。然后按专家 ID 升序送 384 行 BF16 门控矩阵，每行 H 拍，格式同上。每行最后一拍高 32 位同时提供该专家有符号 Q16.16 偏置。此阶段忽略 in_scale。硬件自行计算分数并量化输入。接下来等待专家请求，再按 ds_moe 的 W1、W3、W2 顺序送数。
- host_gate=1 允许主机计算分数并提供量化激活，数据顺序完全使用上文的 ds_moe 协议。
- 新增 error[4] 用于 BF16 输入或门控权重非有限、绝对值达到 32，或门控 logit 达到 40 的情况。
- out_bf16 为对 out_data 再做一次 BF16 最近偶数舍入后的编码，二者共享同一握手。

- `PackedFp4=0` 是独立验证的默认兼容模式。SoC 设为 1，路由专家每拍在 64 位中自低到高打包 16 个 E2M1，连续两拍共用同一比例，每位专家 `3HF/16` 个传输。内部阵列每拍仍做 8 个乘加。共享专家、激活和门控的格式不变。

## Native gate retry

For a direct instance of `ds_moe`, tie `route_fault` low when supplying host scores. The native `ds_chip` frontend drives this input from its sticky range error. The core samples it on the accepted final native score, after all 384 gate rows. A failed route returns **one** response with `req_id=511`, `req_alpha=0` and `ds_chip.error[4]=1`. The response stays stable until `req_ready`. That handshake completes the failed command with a one-cycle `done` pulse. Do not send expert matrices or expect output rows. Reset may discard a stalled response. The next accepted command clears the error.

IDs 0–383 and 384 retain their routed and shared meanings on successful commands. A host processing the retry must use the original activation and recompute the gate before submitting a bypass command. See the [SoC protocol](../full/hardware.md#native-gate-retry) for the firmware and MMIO requirements.
