# SP First Person (Silver Palace / Aurora)

透過 **Z** 鍵切換第一人稱 / 第三人稱，內建 **`F8`** 即時設定面板，支援可見身體與完整頭部影子，不需要 UE4SS。

## 操作方式

- **`Z`**：切換第一人稱 / 第三人稱。
- **`F8`**：開啟 / 關閉右側設定面板（關閉時自動儲存至 `SilverPalace/Saved/SPFirstPerson_Config.txt`）。
- 進入選單、地圖、對話、顯示滑鼠游標、拍照模式（`F6`）或觀察模式時，自動暫時切回第三人稱並還原角色模型、頭骨與陰影。

## 主要功能

- **身體顯示模式（`Body Mode`）**：`Head Only`（預設，可見身體／雙手／服裝／武器）、`Show All`、`Hide All`。
- **脖子處理（`Neck Mode`）**：`Hide Neck`（預設，從領口處收乾淨）、`Hide Head`。
- **完整頭部影子（`Full Head Shadow`）**：以隱藏的姿態同步分身網格投射包含頭與配件的完整陰影。
- **平滑眼睛高度（`Eye Smooth`）**：對相對於角色的眼睛高度做指數平滑並鉗制動畫突波，消除跑步起停跳動同時維持跳躍與斜坡即時反應。
- **原生角色跟隨（`Follow Camera`）**：透過 `bUseControllerRotationYaw` 讓 C++ 原生同步角色與相機方向，避免 A/D 初期前衝與走路抽搐。

## 可調設定（`F8` GUI / `Saved/SPFirstPerson_Config.txt`）

```ini
key=Z
menu_key=F8
fov=90.0
mouse_sens=0.15
invert_y=0
pitch_limit=85.0
eye_height=60.0
mount_eye_height=135.0
forward_offset=10.0
up_offset=2.0
eye_smooth=12.0
hide_mode=head_only
neck_mode=hide_neck
full_shadow=0
keep_shadow=1
auto_resume=1
use_head_socket=1
follow_camera=1
show_hud=1
show_toast=1
```

## 安裝與更新

1. 關閉 Silver Palace。
2. 若曾安裝舊版（`v0.1.0` ~ `v0.5.0`），先在 Aurora 移除舊版。
3. 在 Aurora 選擇 **Add Mods -> Install from Archive**，匯入 `dist/SilverPalace-FirstPerson-Aurora-v0.6.0.zip` 並啟用。

## 狀態檔

執行期間輸出診斷至 `SilverPalace/Saved/SPFirstPerson_Status.txt`（含 `shadow_clones`、`shadow_status`、`hidden_bones`、`pawn_mesh_sockets`、`smooth_rel_z`、`look_src`）。

## 移除方式

在 Aurora 中停用 **SP First Person** 後重新啟動遊戲即可。

> 聲明：非官方模組，使用風險自負。
