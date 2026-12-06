--[[
EffectUtils_MojiHenka.lua by HexBrowns
@文字列変化_H.obj2 の共有部品。require("EffectUtils_MojiHenka") で読む（Script/ 直下に置く）。

  文字の分割（UTF-8 の 1 文字単位）・1 行の並べ方・個別オブジェクトでの描画・LCS・ハッシュ（FNV-1a と fmix32）・
  決定的な順番・イージング。

検証器: AI/scripts/文字列変化_H/verify_moji_henka.py
]]

local bit = require("bit")
local band, bxor, rshift, lshift, tobit = bit.band, bit.bxor, bit.rshift, bit.lshift, bit.tobit

local M = {}

------------------------------------------------------------------------
-- 文字

-- UTF-8 の 1 文字ずつに分ける。戻り値は { {文字, 開始バイト, 終了バイト}, ... }
function M.split(s)
  local out = {}
  local pos = 1
  for ch in tostring(s or ""):gmatch("[%z\1-\127\192-\253][\128-\191]*") do
    out[#out + 1] = { ch, pos, pos + #ch - 1 }
    pos = pos + #ch
  end
  return out
end

-- 描かない文字（空白類）
local BLANK = { [" "] = true, ["\t"] = true, ["\r"] = true, ["\n"] = true, ["\227\128\128"] = true }
function M.is_blank(ch)
  return BLANK[ch] == true
end

------------------------------------------------------------------------
-- フォントと幅

local font = { "", 100, 0, 0xffffff, 0x000000, false, false, key = "" }

-- obj.setfont に渡す値を覚えて適用する（スクリプトの呼び出しごとに要る。lua.txt の obj.setfont）
function M.set_font(name, size, deco, col1, col2, bold, italic)
  font = { name or "", size, deco or 0, col1 or 0xffffff, col2 or 0, bold == true, italic == true }
  font.key = table.concat({ tostring(name), size, deco or 0, tostring(bold == true), tostring(italic == true) }, "|")
  M.apply_font()
end

function M.apply_font()
  obj.setfont(font[1], font[2], font[3], font[4], font[5], font[6], font[7])
end

-- 1 文字の幅。obj.load("text.layout") はオブジェクトを書き換えない（lua.txt）。
-- 測った値はフォントの組ごとに global のキャッシュへ置く（無くても同じ値になる。上限を超えたら捨てる）
MojiHenka_H_width = MojiHenka_H_width or { n = 0, t = {} }
function M.width(ch)
  local cache = MojiHenka_H_width
  local key = font.key .. "\0" .. ch
  local w = cache.t[key]
  if w then return w end
  w = (obj.load("text.layout", ch))
  w = tonumber(w) or 0
  if w <= 0 then
    -- 空白は画像を持たず 0 が返ることがある（推論）。半角は半分、それ以外は 1 字分
    w = (#ch == 1) and font[2] * 0.5 or font[2]
  end
  if cache.n >= 4096 then
    cache.n, cache.t = 0, {}
  end
  cache.t[key] = w
  cache.n = cache.n + 1
  return w
end

-- 1 行に並べる。chars は文字の配列（文字列）。戻り値は各文字の中心 X の配列・各文字の幅の配列・全体の幅。
-- align: 0=左寄せ（オブジェクトの位置から右へ）/ 1=中央揃え / 2=右寄せ
function M.layout(chars, charspace, align)
  local xs, ws = {}, {}
  local n = #chars
  local total = 0
  for i = 1, n do
    ws[i] = M.width(chars[i])
    total = total + ws[i]
  end
  if n > 1 then total = total + charspace * (n - 1) end
  local x = 0
  if align == 1 then
    x = -total / 2
  elseif align == 2 then
    x = -total
  end
  for i = 1, n do
    xs[i] = x + ws[i] / 2
    x = x + ws[i] + charspace
  end
  return xs, ws, total
end

------------------------------------------------------------------------
-- 描画

-- items: { {ch=, x=, y=, alpha=, scale=}, ... }。空白・不透明度 0・拡大率 0 は描かない。
-- 1 文字ずつ個別オブジェクトとして描く（obj.multiobject。後ろのフィルタ効果は文字ごとに掛かる）
function M.draw(items)
  local list = {}
  for i = 1, #items do
    local it = items[i]
    local a = it.alpha or 1
    local s = it.scale or 1
    if not M.is_blank(it.ch) and a > 0 and s > 0 then
      list[#list + 1] = it
    end
  end
  if #list == 0 then return 0 end
  local bx, by, bz = obj.ox, obj.oy, obj.oz
  local ba, bsx, bsy = obj.alpha, obj.sx, obj.sy
  obj.multiobject(#list, function()
    local it = list[obj.index + 1]
    M.apply_font()
    obj.load("text", it.ch)
    local s = it.scale or 1
    obj.ox = bx + it.x
    obj.oy = by + (it.y or 0)
    obj.oz = bz
    obj.alpha = ba * (it.alpha or 1)
    obj.sx = bsx * s
    obj.sy = bsy * s
  end)
  obj.ox, obj.oy, obj.oz = bx, by, bz
  obj.alpha, obj.sx, obj.sy = ba, bsx, bsy
  return #list
end

------------------------------------------------------------------------
-- LCS（最長共通部分列）。a, b は文字列の配列。戻り値は ma[i] = j / mb[j] = i（一致しない所は nil）。
-- 同じ長さの候補が複数あるときは、先頭に近い一致を選ぶ（後ろからの表で前から辿る）

M.MAX_CHARS = 400

function M.lcs(a, b)
  local n, m = math.min(#a, M.MAX_CHARS), math.min(#b, M.MAX_CHARS)
  local w = m + 1
  local L = {}
  for i = n + 1, 1, -1 do
    local row = (i - 1) * w
    for j = m + 1, 1, -1 do
      local v = 0
      if i <= n and j <= m then
        if a[i] == b[j] then
          v = L[i * w + j + 1] + 1
        else
          local d = L[i * w + j]          -- (i + 1, j)
          local r = L[row + j + 1]        -- (i, j + 1)
          v = (d >= r) and d or r
        end
      end
      L[row + j] = v
    end
  end
  local ma, mb = {}, {}
  local i, j = 1, 1
  while i <= n and j <= m do
    if a[i] == b[j] then
      ma[i], mb[j] = j, i
      i, j = i + 1, j + 1
    elseif L[i * w + j] >= L[(i - 1) * w + j + 1] then
      i = i + 1
    else
      j = j + 1
    end
  end
  return ma, mb
end

------------------------------------------------------------------------
-- ハッシュ（32 bit）。LuaJIT の bit は符号付き 32 bit で返す

-- 32 bit の積（下位 32 bit）。double の 53 bit に収まるよう 16 bit に分けて掛ける
local function mul32(a, b)
  local lo = band(b, 0xffff)
  local hi = rshift(b, 16)
  return tobit(a * lo + lshift(tobit(a * hi), 16))
end
M.mul32 = mul32

-- MurmurHash3 の fmix32（1 bit の違いが全体へ広がる）
function M.fmix32(h)
  h = tobit(h)
  h = bxor(h, rshift(h, 16))
  h = mul32(h, tobit(0x85ebca6b))
  h = bxor(h, rshift(h, 13))
  h = mul32(h, tobit(0xc2b2ae35))
  h = bxor(h, rshift(h, 16))
  return h
end

-- FNV-1a（32 bit）。h0 を渡すと続きから
function M.fnv1a(s, h0)
  local h = h0 or tobit(0x811c9dc5)
  for k = 1, #s do
    h = mul32(bxor(h, s:byte(k)), 0x01000193)
  end
  return h
end

local HEX = "0123456789abcdef"

-- 文字列 s とかき混ぜの回 roll から、count 桁の 16 進の文字の配列を作る。
-- s が 1 バイト違えば FNV-1a の値が変わり、各 32 bit の語は fmix32 を通すので全桁が入れ替わる
function M.hex_digits(s, roll, count)
  local base = M.fnv1a(s)
  base = M.fnv1a("#" .. tostring(roll), base)
  local out = {}
  local word = 0
  for k = 0, count - 1 do
    local d = k % 8
    if d == 0 then
      word = M.fmix32(bxor(base, mul32(math.floor(k / 8) + 1, tobit(0x9e3779b9))))
    end
    local v = band(rshift(word, 28 - 4 * d), 15)
    out[k + 1] = HEX:sub(v + 1, v + 1)
  end
  return out
end

-- 0..n-1 の順位を並べ替えた配列（rank[i] = 0 始まりの順位。i は 1 始まり）。seed と salt で決まる
function M.shuffle_rank(n, seed, salt)
  local s = M.fmix32(bxor(tobit(math.floor(tonumber(seed) or 0)), tobit(salt or 0x5bd1e995)))
  local idx, key = {}, {}
  for i = 1, n do
    idx[i] = i
    key[i] = M.fmix32(bxor(s, mul32(i, tobit(0x9e3779b9))))
  end
  table.sort(idx, function(p, q)
    if key[p] ~= key[q] then return key[p] < key[q] end
    return p < q
  end)
  local rank = {}
  for r = 1, n do
    rank[idx[r]] = r - 1
  end
  return rank
end

------------------------------------------------------------------------
-- 時間

function M.clamp01(v)
  if v < 0 then return 0 end
  if v > 1 then return 1 end
  return v
end

-- 0=リニア / 1=イーズインアウト / 2=イーズアウト / 3=イーズイン（3 次）
function M.ease(t, mode)
  t = M.clamp01(t)
  if mode == 1 then
    return t * t * (3 - 2 * t)
  elseif mode == 2 then
    local u = 1 - t
    return 1 - u * u * u
  elseif mode == 3 then
    return t * t * t
  end
  return t
end

-- ずらし: 群の中の順位 r（0 始まり）/ 数 n の要素が、群の進行度 tp のときの自分の進行度。
-- stagger は 0..1。0 なら全員が同時、1 に近いほど 1 つずつ順に動く
function M.staggered(tp, r, n, stagger)
  local d = 0
  if n > 1 then d = stagger * r / (n - 1) end
  local dur = 1 - stagger
  if dur < 1e-6 then
    return (tp >= d and tp > 0) and 1 or 0
  end
  return M.clamp01((tp - d) / dur)
end

return M
