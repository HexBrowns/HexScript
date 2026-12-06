--[[
EffectUtils_DistanceField.lua by HexBrowns
@距離場_H.anm2 の各セクションが共有する、距離場（最寄りの輪郭画素の座標）を作る処理。
require("EffectUtils_DistanceField") で読む（Script/ 直下に置く。require は呼んだスクリプトのフォルダしか探さない）。

仕組み（Jump Flooding Algorithm）
  1. 種: しきい値以上のアルファを「内側」とし、内側の画素のうち 4 近傍に外側がある画素（内側の輪郭）を種にする
     種の座標は画素の中心（ps_df_seed）。opt.subpixel では、アルファの境界の側へ小数でずらす（ps_df_seed_sub。距離の縁取りだけ）
  2. 段: 歩幅 2^(k-1), …, 2, 1 の順に、自分と 8 方向の歩幅先の画素が持つ種のうち、いちばん近いものを持ち直す
     全段のときは最後に歩幅 1 をもう 1 回足す（JFA+1。取りこぼしが減る）
  3. 段数を途中で止めると、遠くの種が届かず、ブロック状の誤ったボロノイの模様が残る（演出として使える）

バッファの中身（object に置く。RGBA 16bit float）
  R, G = 種の座標 x, y を 64 で割った商、B, A = 64 で割った余り。種が無い画素は R = G = -1
  half の整数は 2048 までしか正確でないので、座標を商と余りに分けて 16384 まで正確に持つ
  （opt.subpixel の小数と build_half の .25 / .75 は余りの側に入る。刻みは 1/32 px 以下）

バッファの使い方: build の cache は元の画像の 1 枚だけ（M.CACHE_SRC）。距離場は object 上で object を入力に回す
（target と resource が同じなら本体が複製して渡す。lua.txt の obj.pixelshader）。
build_half は object を元の画像のままにして、縦横 1/2 の距離場を M.CACHE_HALF の上で回す（M.CACHE_SRC は使わない）。
シェーダーは @距離の縁取り セクションに置き、ここからは "登録名@距離の縁取り@距離場_H" で呼ぶ。

検証器: AI/scripts/距離場_H/verify_jfa.py・verify_contour_noise.py（build_half）
]]

local budget = require("EffectUtils_Budget")

local M = {}

M.TAG = "距離場_H"
M.SHADER_HOME = "@距離の縁取り@距離場_H"
M.CACHE_SRC = "cache:distfield/src"
M.CACHE_HALF = "cache:distfield/half"
M.IMAGE_MAX = 16384

-- 全段の数（最初の歩幅を 2^(k-1) にして、届く距離 2^k - 1 が最大辺 - 1 以上になる k）
function M.full_steps(w, h)
  local n = math.max(w, h)
  local k = 0
  while 2 ^ k < n do k = k + 1 end
  return k
end

-- 回す歩幅の列。steps = 0 なら全段 + 歩幅 1（JFA+1）、1 以上なら大きい歩幅から steps 段だけ。
-- reach（px）を渡すと、steps = 0 のとき全段のうち「届く距離 2^k - 1 が reach 以上になる最小の k」までに減らす
-- （v1.01: 縁取りのように近くの距離しか使わない節は、画像の大きさでなく使う距離で段数が決まる。
--   reach より遠い画素は合成で効かないか、どの種を持っていても結果が変わらない。AI/scripts/距離場_H/verify_jfa.py）
function M.step_list(w, h, steps, reach)
  local k = M.full_steps(w, h)
  if (steps == nil or steps <= 0) and reach and reach > 0 then
    local kr = 0
    while 2 ^ kr < reach + 1 do kr = kr + 1 end
    if kr < k then k = kr end
  end
  local list = {}
  for i = k - 1, 0, -1 do
    list[#list + 1] = 2 ^ i
  end
  if steps == nil or steps <= 0 then
    list[#list + 1] = 1
  else
    while #list > steps do
      table.remove(list)
    end
  end
  return list
end

-- 外へ広げる余白（px）を、枠（cache 1 枚）と最大テクスチャに収まるまで縮める
function M.fit_pad(w, h, pad)
  pad = math.max(0, math.ceil(pad))
  while pad > 0 do
    local ew, eh = w + 2 * pad, h + 2 * pad
    if ew <= M.IMAGE_MAX and eh <= M.IMAGE_MAX and budget.fits(ew * eh) then break end
    pad = math.floor(pad * 0.9)
  end
  return pad
end

-- 距離場を作る。
--   opt.pad       外へ広げる余白（px）。通常のオブジェクトだけ広げる（フィルタオブジェクトはサイズを変えられない）
--   opt.threshold 内側とみなすアルファ（0〜1）
--   opt.steps     段数（0 で全段）
--   opt.reach     使う距離の上限（px）。段数 0 のとき、これに届く分の段だけ回す（省略で画像いっぱいまで）
--   opt.subpixel  true なら種をアルファの境界の小数の位置に置く（省略で画素の中心）
-- 戻り値: 成功なら true, 回した段数。このとき object = 距離場、M.CACHE_SRC = 元の画像（乗算済み、広げた後の大きさ）
-- 枠に収まらなければ警告を 1 回出して false（object は元のまま）
function M.build(opt)
  local is_filter = obj.getinfo("filter") and true or false
  if not is_filter and (opt.pad or 0) > 0 then
    local pad = M.fit_pad(obj.w, obj.h, opt.pad)
    if pad > 0 then
      obj.effect("領域拡張", "上", pad, "下", pad, "左", pad, "右", pad, "塗りつぶし", 0)
    end
  end
  local w, h = obj.w, obj.h
  if not budget.check(M.TAG, w, h, w * h) then
    return false, 0
  end
  obj.copybuffer(M.CACHE_SRC, "object")
  -- 範囲外を内側とみなすか: フィルタオブジェクトは画面の端を輪郭にしない。オブジェクトは外側が透明なので輪郭にする
  local oob_inside = is_filter and 1 or 0
  local seed_name = opt.subpixel and "ps_df_seed_sub" or "ps_df_seed"
  obj.pixelshader(seed_name .. M.SHADER_HOME, "object", M.CACHE_SRC,
    { w, h, opt.threshold, oob_inside })
  local list = M.step_list(w, h, opt.steps, opt.reach)
  for i = 1, #list do
    obj.pixelshader("ps_df_step" .. M.SHADER_HOME, "object", "object", { w, h, list[i], 0 })
  end
  return true, #list
end

-- 縦横 1/2 の距離場を作る（重い効果のプレビューモード用）。広げない。object は元の画像のまま。
--   opt.threshold 内側とみなすアルファ（0〜1）
--   opt.steps     段数（0 で全段）
--   opt.reach     使う距離の上限（元の画像の px。中で半分にする）。省略で画像いっぱいまで
-- M.CACHE_HALF（ceil(w/2) x ceil(h/2)）に、元の画像から 1/2 の種を置き（ps_df_seed_half）、段をその上で回す。
-- 1/2 の画素の種は、元の 2x2 にある元の解像度の種の 1 つ。持つ座標 e は 1/2 の画素の座標（小数）で、
-- 元の画像の画素の座標にするには e * 2 + 0.5
-- 戻り値: 成功なら true, 回した段数。このとき M.CACHE_HALF = 距離場
-- 枠に収まらなければ警告を 1 回出して false
function M.build_half(opt)
  local w, h = obj.w, obj.h
  local hw, hh = math.ceil(w / 2), math.ceil(h / 2)
  if not budget.check(M.TAG, w, h, hw * hh) then
    return false, 0
  end
  local oob_inside = obj.getinfo("filter") and 1 or 0
  obj.clearbuffer(M.CACHE_HALF, hw, hh)
  obj.pixelshader("ps_df_seed_half" .. M.SHADER_HOME, M.CACHE_HALF, "object",
    { w, h, opt.threshold, oob_inside })
  local list = M.step_list(hw, hh, opt.steps, opt.reach and opt.reach / 2)
  for i = 1, #list do
    obj.pixelshader("ps_df_step" .. M.SHADER_HOME, M.CACHE_HALF, M.CACHE_HALF, { hw, hh, list[i], 0 })
  end
  return true, #list
end

return M
