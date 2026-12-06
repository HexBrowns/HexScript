--[[
EffectUtils_GridSearch: グリッド上の経路探索と迷路生成（@経路探索_H.obj2 の共有部品）。

すべて種とパラメータだけから決まる（前のフレームの結果に頼らない）。重い計算は M.get_search / M.get_maze が
パラメータの文字列をキーにしてこのモジュールの表に覚えておくが、覚えていなくても同じ結果になる。

  格子の番号: c = y * gw + x（0 始まり、左上が 0）
  探索の記録: close_t[c] = 何番目に展開したか（1 始まり。展開しなかったら INF）
              push_t[c]  = 初めてフロンティアに入ったときの展開数（始点は 0。入らなかったら INF）
              ある展開数 n で「展開済み」は close_t <= n、「フロンティア」は push_t <= n < close_t
  迷路の記録: open_t[c]  = 通路になった手（0 は最初から通路。ならなければ -1）
              act_s / act_e = スタック（穴掘り法）や候補（Prim 法）にある間 [act_s, act_e)
              head[k]    = k 手目の先端のセル

検証器: AI/scripts/経路探索_H/verify_gridsearch.py
]]

local ffi = require("ffi")
local bit = require("bit")
local bxor, rshift = bit.bxor, bit.rshift
local floor, min, max, abs, sqrt = math.floor, math.min, math.max, math.abs, math.sqrt

local M = {}

M.INF = 2147483647
local INF = M.INF
local TWO32 = 4294967296
local SQRT2 = sqrt(2)

-- ---- 乱数（32bit の整数ハッシュ。倍精度で正確に計算できるよう、掛け算は 16bit ずつに分ける）

local function mul32(a, c)
  local lo = c % 65536
  local hi = (c - lo) / 65536
  return (a * lo + ((a * hi) % 65536) * 65536) % TWO32
end

local function mix(h)
  h = bxor(h, rshift(h, 16)) % TWO32
  h = mul32(h, 0x7feb352d)
  h = bxor(h, rshift(h, 15)) % TWO32
  h = mul32(h, 0x846ca68b)
  h = bxor(h, rshift(h, 16)) % TWO32
  return h
end
M.mix = mix

-- 種と用途（salt）ごとの数列の起点
local function stream(seed, salt)
  return mix((mix((floor(seed) % TWO32 + 0x9e3779b9) % TWO32) + salt * 40503) % TWO32)
end
M.stream = stream

-- 数列の k 番目（0 以上 2^32 未満の整数）
local function draw(base, k)
  return mix((base + k) % TWO32)
end
M.draw = draw

local function u01(base, k)
  return draw(base, k) / TWO32
end

-- ---- 値ノイズ（格子点のハッシュを smoothstep で補間。0〜1）

local function value_noise_field(gw, gh, spacing, base)
  local out = ffi.new("double[?]", gw * gh)
  local lw = floor((gw - 1) / spacing) + 2
  local lat = {}
  for j = 0, floor((gh - 1) / spacing) + 1 do
    for i = 0, lw - 1 do
      lat[j * lw + i] = u01(base, j * lw + i)
    end
  end
  for y = 0, gh - 1 do
    local fy = y / spacing
    local j = floor(fy)
    local ty = fy - j
    ty = ty * ty * (3 - 2 * ty)
    for x = 0, gw - 1 do
      local fx = x / spacing
      local i = floor(fx)
      local tx = fx - i
      tx = tx * tx * (3 - 2 * tx)
      local a = lat[j * lw + i] + (lat[j * lw + i + 1] - lat[j * lw + i]) * tx
      local b = lat[(j + 1) * lw + i] + (lat[(j + 1) * lw + i + 1] - lat[(j + 1) * lw + i]) * tx
      out[y * gw + x] = a + (b - a) * ty
    end
  end
  return out
end

-- ---- 迷路生成

M.MAZE_DFS, M.MAZE_PRIM, M.MAZE_KRUSKAL, M.MAZE_BINARY = 0, 1, 2, 3

-- mw x mh 部屋の迷路を (2mw+1) x (2mh+1) の格子に作る。algo は上の 4 つ
function M.maze(mw, mh, algo, seed)
  mw, mh = max(1, floor(mw)), max(1, floor(mh))
  local gw, gh = 2 * mw + 1, 2 * mh + 1
  local N = gw * gh
  local open_t = ffi.new("int32_t[?]", N)
  local act_s = ffi.new("int32_t[?]", N)
  local act_e = ffi.new("int32_t[?]", N)
  for i = 0, N - 1 do open_t[i] = -1; act_s[i] = INF; act_e[i] = INF end
  local head = {}
  local rb = stream(seed, 11 + algo)
  local rk = 0
  local function rnd(n)
    rk = rk + 1
    return draw(rb, rk) % n
  end
  local function gc(m) -- 部屋の番号 → 格子の番号
    local mx = m % mw
    local my = (m - mx) / mw
    return (2 * my + 1) * gw + 2 * mx + 1
  end
  local function wallc(a, b) -- 隣り合う部屋の間の壁の格子の番号
    return (gc(a) + gc(b)) / 2
  end
  -- 部屋の隣（上・右・下・左の順）
  local function nbrs(m)
    local mx = m % mw
    local my = (m - mx) / mw
    local t = {}
    if my > 0 then t[#t + 1] = m - mw end
    if mx < mw - 1 then t[#t + 1] = m + 1 end
    if my < mh - 1 then t[#t + 1] = m + mw end
    if mx > 0 then t[#t + 1] = m - 1 end
    return t
  end
  local steps = 0
  local M_N = mw * mh

  if algo == M.MAZE_DFS then
    local visited = {}
    local start = rnd(M_N)
    local stack, via = { start }, { -1 }
    visited[start] = true
    steps = 1
    open_t[gc(start)] = 1; act_s[gc(start)] = 1
    head[1] = gc(start)
    while #stack > 0 do
      local top = stack[#stack]
      local cand = {}
      for _, n in ipairs(nbrs(top)) do
        if not visited[n] then cand[#cand + 1] = n end
      end
      steps = steps + 1
      if #cand > 0 then
        local n = cand[rnd(#cand) + 1]
        visited[n] = true
        local w = wallc(top, n)
        open_t[w] = steps; act_s[w] = steps
        open_t[gc(n)] = steps; act_s[gc(n)] = steps
        stack[#stack + 1] = n
        via[#via + 1] = w
        head[steps] = gc(n)
      else
        act_e[gc(top)] = steps
        if via[#via] >= 0 then act_e[via[#via]] = steps end
        stack[#stack] = nil
        via[#via] = nil
        head[steps] = (#stack > 0) and gc(stack[#stack]) or -1
      end
    end
  elseif algo == M.MAZE_PRIM then
    local state = {} -- nil=未着手 / 1=候補 / 2=迷路
    local start = rnd(M_N)
    local front = {}
    steps = 1
    state[start] = 2
    open_t[gc(start)] = 1
    head[1] = gc(start)
    local function add_front(m, k)
      for _, n in ipairs(nbrs(m)) do
        if state[n] == nil then
          state[n] = 1
          front[#front + 1] = n
          act_s[gc(n)] = k
        end
      end
    end
    add_front(start, 1)
    while #front > 0 do
      steps = steps + 1
      local r = rnd(#front) + 1
      local c = front[r]
      front[r] = front[#front]
      front[#front] = nil
      local cand = {}
      for _, n in ipairs(nbrs(c)) do
        if state[n] == 2 then cand[#cand + 1] = n end
      end
      local n = cand[rnd(#cand) + 1]
      state[c] = 2
      local w = wallc(c, n)
      open_t[w] = steps
      open_t[gc(c)] = steps
      act_e[gc(c)] = steps
      head[steps] = gc(c)
      add_front(c, steps)
    end
  elseif algo == M.MAZE_KRUSKAL then
    for m = 0, M_N - 1 do open_t[gc(m)] = 0 end
    local ea, eb = {}, {}
    for m = 0, M_N - 1 do
      local mx = m % mw
      if mx < mw - 1 then ea[#ea + 1] = m; eb[#eb + 1] = m + 1 end
      if m + mw < M_N then ea[#ea + 1] = m; eb[#eb + 1] = m + mw end
    end
    for i = #ea, 2, -1 do -- Fisher-Yates
      local j = rnd(i) + 1
      ea[i], ea[j] = ea[j], ea[i]
      eb[i], eb[j] = eb[j], eb[i]
    end
    local parent = {}
    for m = 0, M_N - 1 do parent[m] = m end
    local function find(a)
      while parent[a] ~= a do
        parent[a] = parent[parent[a]]
        a = parent[a]
      end
      return a
    end
    for i = 1, #ea do
      local ra, rb2 = find(ea[i]), find(eb[i])
      if ra ~= rb2 then
        parent[ra] = rb2
        steps = steps + 1
        local w = wallc(ea[i], eb[i])
        open_t[w] = steps
        head[steps] = w
      end
    end
  else -- 二分木法: 上の行から順に、各部屋で北か東の壁を 1 つ崩す
    for m = 0, M_N - 1 do
      local mx = m % mw
      local my = (m - mx) / mw
      steps = steps + 1
      open_t[gc(m)] = steps
      head[steps] = gc(m)
      local can_n, can_e = my > 0, mx < mw - 1
      local n = nil
      if can_n and can_e then
        n = (rnd(2) == 0) and (m - mw) or (m + 1)
      elseif can_n then
        n = m - mw
      elseif can_e then
        n = m + 1
      end
      if n ~= nil then open_t[wallc(m, n)] = steps end
    end
  end

  return {
    gw = gw, gh = gh, mw = mw, mh = mh, algo = algo,
    open_t = open_t, act_s = act_s, act_e = act_e, head = head, steps = steps,
  }
end

-- ---- 探索する格子（壁と重み）

M.OBST_RANDOM, M.OBST_MAZE, M.OBST_NONE = 0, 1, 2

local function clampi(v, a, b) return max(a, min(b, floor(v + 0.5))) end

-- 迷路の格子では、部屋（奇数の座標）に寄せる
local function snap_odd(v, n)
  v = clampi(v, 1, n - 2)
  if v % 2 == 0 then v = v - 1 end
  return max(1, v)
end

-- p: gw, gh, obstacle, density(0〜1), clump(0〜1), maze_algo, breach(0〜1), seed, weight(0〜1), sx, sy, gx, gy
function M.build_grid(p)
  local gw, gh = max(2, floor(p.gw)), max(2, floor(p.gh))
  local N = gw * gh
  local wall = ffi.new("uint8_t[?]", N)
  local sx, sy, tx, ty
  if p.obstacle == M.OBST_MAZE and gw >= 3 and gh >= 3 then
    local mz = M.maze((gw - 1) / 2, (gh - 1) / 2, p.maze_algo, p.seed)
    for i = 0, N - 1 do wall[i] = 1 end
    for y = 0, mz.gh - 1 do
      for x = 0, mz.gw - 1 do
        if mz.open_t[y * mz.gw + x] >= 0 then wall[y * gw + x] = 0 end
      end
    end
    -- 壁を崩す: 部屋と部屋の間の壁（片方の座標だけが偶数）を、割合 breach で通路にする
    if p.breach > 0 then
      local rb = stream(p.seed, 31)
      for y = 1, mz.gh - 2 do
        for x = 1, mz.gw - 2 do
          if (x + y) % 2 == 1 then
            local c = y * gw + x
            if wall[c] == 1 and u01(rb, c) < p.breach then wall[c] = 0 end
          end
        end
      end
    end
    sx, sy = snap_odd(p.sx, mz.gw), snap_odd(p.sy, mz.gh)
    tx, ty = snap_odd(p.gx, mz.gw), snap_odd(p.gy, mz.gh)
  else
    if p.obstacle == M.OBST_RANDOM and p.density > 0 then
      local rb = stream(p.seed, 21)
      if p.clump <= 0 then
        for i = 0, N - 1 do
          if u01(rb, i) < p.density then wall[i] = 1 end
        end
      else
        -- 塊: 値ノイズを、壁の割合が密度になるしきい値で切る（4096 段のヒストグラムで分位点を取る）
        local spacing = 1 + p.clump * 15
        local nf = value_noise_field(gw, gh, spacing, rb)
        local jit = 0.12 * (1 - p.clump)
        local rj = stream(p.seed, 22)
        local hist = ffi.new("int32_t[4096]")
        for i = 0, N - 1 do
          local v = (nf[i] + jit * u01(rj, i)) / (1 + jit)
          nf[i] = v
          local b = min(4095, max(0, floor(v * 4096)))
          hist[b] = hist[b] + 1
        end
        local want, acc, thr = p.density * N, 0, 0
        for b = 0, 4095 do
          if acc >= want then break end
          acc = acc + hist[b]
          thr = (b + 1) / 4096
        end
        for i = 0, N - 1 do
          if nf[i] < thr then wall[i] = 1 end
        end
      end
    end
    sx, sy = clampi(p.sx, 0, gw - 1), clampi(p.sy, 0, gh - 1)
    tx, ty = clampi(p.gx, 0, gw - 1), clampi(p.gy, 0, gh - 1)
    -- 始点と終点のまわり 3x3 を空ける（1 マスだけ空けると周りの壁に閉じ込められやすい）
    for _, q in ipairs({ { sx, sy }, { tx, ty } }) do
      for y = max(0, q[2] - 1), min(gh - 1, q[2] + 1) do
        for x = max(0, q[1] - 1), min(gw - 1, q[1] + 1) do wall[y * gw + x] = 0 end
      end
    end
  end
  local s, g = sy * gw + sx, ty * gw + tx
  wall[s] = 0
  wall[g] = 0
  local cost = nil
  if p.weight > 0 then
    cost = ffi.new("double[?]", N)
    local nf = value_noise_field(gw, gh, 5, stream(p.seed, 41))
    for i = 0, N - 1 do cost[i] = 1 + p.weight * 9 * nf[i] end
  end
  return { gw = gw, gh = gh, N = N, wall = wall, cost = cost, s = s, g = g }
end

-- ---- 探索

M.BFS, M.DIJKSTRA, M.ASTAR, M.DFS, M.GREEDY = 0, 1, 2, 3, 4

-- 優先度付きキュー（2 段のキーと通し番号。同じキーなら先に入れた方が先）
local function heap_new() return { n = 0, k1 = {}, k2 = {}, sq = {}, c = {}, p = {} } end
local function less(h, i, j)
  local a, b = h.k1[i], h.k1[j]
  if a ~= b then return a < b end
  a, b = h.k2[i], h.k2[j]
  if a ~= b then return a < b end
  return h.sq[i] < h.sq[j]
end
local function swap(h, i, j)
  h.k1[i], h.k1[j] = h.k1[j], h.k1[i]
  h.k2[i], h.k2[j] = h.k2[j], h.k2[i]
  h.sq[i], h.sq[j] = h.sq[j], h.sq[i]
  h.c[i], h.c[j] = h.c[j], h.c[i]
end
local function heap_push(h, k1, k2, sq, c)
  local n = h.n + 1
  h.n = n
  h.k1[n], h.k2[n], h.sq[n], h.c[n] = k1, k2, sq, c
  while n > 1 do
    local p = floor(n / 2)
    if less(h, n, p) then swap(h, n, p); n = p else break end
  end
end
local function heap_pop(h)
  local c = h.c[1]
  local n = h.n
  swap(h, 1, n)
  h.n = n - 1
  n = n - 1
  local i = 1
  while true do
    local l, r, m = 2 * i, 2 * i + 1, i
    if l <= n and less(h, l, m) then m = l end
    if r <= n and less(h, r, m) then m = r end
    if m == i then break end
    swap(h, i, m)
    i = m
  end
  return c
end

-- 近傍（右・下・左・上、続けて斜め）
local DX = { 1, 0, -1, 0, 1, -1, -1, 1 }
local DY = { 0, 1, 0, -1, 1, 1, -1, -1 }

-- algo は上の 5 つ、eight は 8 近傍か
function M.search(G, algo, eight)
  local gw, gh, N = G.gw, G.gh, G.N
  local wall, cost = G.wall, G.cost
  local close_t = ffi.new("int32_t[?]", N)
  local push_t = ffi.new("int32_t[?]", N)
  local parent = ffi.new("int32_t[?]", N)
  local order = ffi.new("int32_t[?]", N)
  for i = 0, N - 1 do close_t[i] = INF; push_t[i] = INF; parent[i] = -1 end
  local nd = eight and 8 or 4
  local s, g = G.s, G.g
  local gx, gy = g % gw, floor(g / gw)

  -- c から d 番目の向きへ進めるか。進めるならその先の番号と、進む重さ（斜めは √2 倍）
  local function step(c, d)
    local x, y = c % gw, (c - c % gw) / gw
    local nx, ny = x + DX[d], y + DY[d]
    if nx < 0 or ny < 0 or nx >= gw or ny >= gh then return nil end
    local n = ny * gw + nx
    if wall[n] ~= 0 then return nil end
    local k = 1
    if d > 4 then
      -- 斜めは、角を削らない（両脇の 2 マスが空いているときだけ）
      if wall[y * gw + nx] ~= 0 or wall[ny * gw + x] ~= 0 then return nil end
      k = SQRT2
    end
    return n, k * (cost and cost[n] or 1)
  end
  local function hdist(c)
    local dx, dy = abs(c % gw - gx), abs(floor(c / gw) - gy)
    if eight then return max(dx, dy) + (SQRT2 - 1) * min(dx, dy) end
    return dx + dy
  end

  local E = 0
  push_t[s] = 0
  if algo == M.BFS then
    local q, qh, qt = ffi.new("int32_t[?]", N), 0, 1
    q[0] = s
    while qh < qt do
      local c = q[qh]
      qh = qh + 1
      E = E + 1
      close_t[c] = E
      order[E - 1] = c
      if c == g then break end
      for d = 1, nd do
        local n = step(c, d)
        if n and push_t[n] == INF then
          push_t[n] = E
          parent[n] = c
          q[qt] = n
          qt = qt + 1
        end
      end
    end
  elseif algo == M.DFS then
    -- 取り出すときに展開する（積んだ順の逆に這う）。親は積んだ側のセル
    local sc, sp, sn = { s }, { -1 }, 1
    while sn > 0 do
      local c, pc = sc[sn], sp[sn]
      sc[sn], sp[sn] = nil, nil
      sn = sn - 1
      if close_t[c] == INF then
        E = E + 1
        close_t[c] = E
        order[E - 1] = c
        parent[c] = pc
        if c == g then break end
        for d = nd, 1, -1 do
          local n = step(c, d)
          if n and close_t[n] == INF then
            sn = sn + 1
            sc[sn], sp[sn] = n, c
            if push_t[n] == INF then push_t[n] = E end
          end
        end
      end
    end
  else
    local gd = ffi.new("double[?]", N)
    for i = 0, N - 1 do gd[i] = 1e300 end
    gd[s] = 0
    local h = heap_new()
    local sq = 0
    local function key(c)
      if algo == M.DIJKSTRA then return gd[c], 0 end
      if algo == M.ASTAR then
        local hh = hdist(c)
        return gd[c] + hh, hh
      end
      return hdist(c), 0
    end
    local k1, k2 = key(s)
    heap_push(h, k1, k2, sq, s)
    while h.n > 0 do
      local c = heap_pop(h)
      if close_t[c] == INF then
        E = E + 1
        close_t[c] = E
        order[E - 1] = c
        if c == g then break end
        for d = 1, nd do
          local n, w = step(c, d)
          if n and close_t[n] == INF then
            if algo == M.GREEDY then
              if push_t[n] == INF then
                push_t[n] = E
                parent[n] = c
                gd[n] = gd[c] + w
                sq = sq + 1
                k1, k2 = key(n)
                heap_push(h, k1, k2, sq, n)
              end
            else
              local ng = gd[c] + w
              if ng < gd[n] then
                gd[n] = ng
                parent[n] = c
                if push_t[n] == INF then push_t[n] = E end
                sq = sq + 1
                k1, k2 = key(n)
                heap_push(h, k1, k2, sq, n)
              end
            end
          end
        end
      end
    end
  end

  local R = { gw = gw, gh = gh, N = N, close_t = close_t, push_t = push_t, parent = parent,
              order = order, E = E, found = (close_t[g] ~= INF), s = s, g = g, grid = G }
  if R.found then
    R.path = M.trace(R, g)
    R.cost = M.path_cost(G, R.path)
  else
    R.path = {}
    R.cost = -1
  end
  return R
end

-- c から始点までの親をたどり、始点 → c の順の表で返す
function M.trace(R, c)
  local t = {}
  local guard = R.N + 1
  while c >= 0 and guard > 0 do
    t[#t + 1] = c
    c = R.parent[c]
    guard = guard - 1
  end
  local n = #t
  for i = 1, floor(n / 2) do t[i], t[n + 1 - i] = t[n + 1 - i], t[i] end
  return t
end

-- 経路の重さ（入るセルの重さ。斜めは √2 倍）
function M.path_cost(G, path)
  local gw, total = G.gw, 0
  for i = 2, #path do
    local a, b = path[i - 1], path[i]
    local diag = (a % gw ~= b % gw) and (floor(a / gw) ~= floor(b / gw))
    total = total + (diag and SQRT2 or 1) * (G.cost and G.cost[b] or 1)
  end
  return total
end

-- ---- 結果の覚え置き（パラメータの文字列をキーに、新しいものから 8 件）

local CACHE_MAX = 8
M._cache = M._cache or {}

local function memo(key, make)
  local c = M._cache
  for i = 1, #c do
    if c[i].key == key then
      local e = table.remove(c, i)
      table.insert(c, 1, e)
      return e.val
    end
  end
  local v = make()
  table.insert(c, 1, { key = key, val = v })
  while #c > CACHE_MAX do c[#c] = nil end
  return v
end

function M.get_search(p, algo, eight)
  local key = string.format("S|%d|%s|%d|%d|%d|%.6f|%.6f|%d|%.6f|%d|%.6f|%d|%d|%d|%d",
    algo, eight and "8" or "4", p.gw, p.gh, p.obstacle, p.density, p.clump, p.maze_algo, p.breach,
    p.seed, p.weight, p.sx, p.sy, p.gx, p.gy)
  return memo(key, function() return M.search(M.build_grid(p), algo, eight) end)
end

function M.get_maze(mw, mh, algo, seed)
  local key = string.format("M|%d|%d|%d|%d", mw, mh, algo, seed)
  return memo(key, function() return M.maze(mw, mh, algo, seed) end)
end

function M.clear_cache()
  M._cache = {}
end

-- ---- 描画の部品

function M.rgb(col)
  col = floor(col or 0)
  local r = floor(col / 65536) % 256
  local g = floor(col / 256) % 256
  return r, g, col % 256
end

-- 色つきの四角の頂点（{x,y,z,r,g,b,a} の形。座標は画像の中心が原点）を quads に足す。
-- 色は α を掛けないストレートで渡す（au2-shader-lua「obj.drawpoly の頂点色」。ここでは α = 1 だけを使う）
function M.add_rect(quads, x0, y0, x1, y1, r, g, b)
  if x1 <= x0 or y1 <= y0 then return end
  quads[#quads + 1] = { x0, y0, 0, r, g, b, 1 }
  quads[#quads + 1] = { x1, y0, 0, r, g, b, 1 }
  quads[#quads + 1] = { x1, y1, 0, r, g, b, 1 }
  quads[#quads + 1] = { x0, y1, 0, r, g, b, 1 }
end

-- (ax,ay) から (bx,by) へ太さ w の帯（画面で時計回り＝表）
function M.add_segment(quads, ax, ay, bx, by, w, r, g, b)
  local dx, dy = bx - ax, by - ay
  local len = sqrt(dx * dx + dy * dy)
  if len <= 0 then return end
  local px, py = dy / len * w / 2, -dx / len * w / 2
  quads[#quads + 1] = { ax + px, ay + py, 0, r, g, b, 1 }
  quads[#quads + 1] = { bx + px, by + py, 0, r, g, b, 1 }
  quads[#quads + 1] = { bx - px, by - py, 0, r, g, b, 1 }
  quads[#quads + 1] = { ax - px, ay - py, 0, r, g, b, 1 }
end

-- 格子の色（gw x gh の RGBA 8bit・ストレート）を fill(px) で書き、セル cell 画素に補間なしで拡大して object にする。
-- quads（色つきの四角）はその上に描く。成功で true
function M.present(obj, gw, gh, cell, fill, quads)
  local name = "cache:gsrch/grid"
  obj.clearbuffer(name, gw, gh)
  local data, dw, dh = obj.getpixeldata(name)
  if data == nil or dw ~= gw or dh ~= gh then return false end
  local px = ffi.cast("uint8_t*", data)
  fill(px)
  obj.putpixeldata(name, data, gw, gh)
  local W, H = gw * cell, gh * cell
  obj.copybuffer("object", name)
  obj.setoption("drawtarget", "tempbuffer", W, H)
  obj.setoption("sampler", "dot")
  obj.drawpoly(-W / 2, -H / 2, 0, W / 2, -H / 2, 0, W / 2, H / 2, 0, -W / 2, H / 2, 0,
    0, 0, gw, 0, gw, gh, 0, gh)
  obj.setoption("sampler")
  if quads and #quads > 0 then obj.drawpoly(quads) end
  obj.setoption("drawtarget", "framebuffer")
  obj.setoption("draw_state", false)
  obj.copybuffer("object", "tempbuffer")
  return true
end

-- 格子線（セルの境目に太さ lw の線）。外周も引く
function M.add_grid_lines(quads, gw, gh, cell, lw, r, g, b)
  if lw <= 0 then return end
  local W, H = gw * cell, gh * cell
  for i = 0, gw do
    local x = i * cell - W / 2
    M.add_rect(quads, max(-W / 2, x - lw / 2), -H / 2, min(W / 2, x + lw / 2), H / 2, r, g, b)
  end
  for j = 0, gh do
    local y = j * cell - H / 2
    M.add_rect(quads, -W / 2, max(-H / 2, y - lw / 2), W / 2, min(H / 2, y + lw / 2), r, g, b)
  end
end

-- 大きさの上限: 画像の最大サイズと、cache / tempbuffer の枠（1600 万ドット）に収まるようセルを縮める
function M.fit_cell(gw, gh, cell, image_max)
  cell = max(1, floor(cell))
  cell = min(cell, floor(image_max / gw), floor(image_max / gh))
  local lim = floor(sqrt(12000000 / (gw * gh)))
  return max(1, min(cell, lim))
end

return M
