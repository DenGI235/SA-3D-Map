script_name('SA 3D Map')
script_author('local')
script_version('1.2.1')
script_description('3D-карта штата в меню паузы (пункт "Карта"). Геометрия - настоящие модели игры, рендер через Direct3D с z-буфером. /map3d - открыть вне меню, /map3d on|off, /radar3d on|off.')
script_properties('work-in-pause')

require 'lib.moonloader'
local imgui = require 'mimgui'
local ffi = require 'ffi'
local bit = require 'bit'
local memory = require 'memory'
local vk = require 'vkeys'
local lib = imgui.lib

-------------------------------------------------------------------------------
-- Настройки
-------------------------------------------------------------------------------
local MENU_MAP_PAGE = 5          -- страница "Карта" в меню паузы
local MENU_PAGE_ADDR = 0xBA68A5  -- FrontEndMenuManager.m_nCurrentScreen (GTA SA 1.0 US)
local DEFAULT_YAW, DEFAULT_TILT = 323, 47
local MAX_PPM = 16               -- максимальное приближение, пикселей на метр
local UPLOAD_BYTES_PER_FRAME = 12 * 1024 * 1024
local DATA_FILE = getWorkingDirectory() .. '\\resource\\sa3dmap\\world.bin'
local ROADS_FILE = getWorkingDirectory() .. '\\resource\\sa3dmap\\roads.bin'
local RADAR_RT = 512             -- размер картинки для радара (квадрат), пикселей

-------------------------------------------------------------------------------
-- Direct3D 9 через vtable
-------------------------------------------------------------------------------
ffi.cdef[[
typedef struct { float m[16]; } S3D_MATRIX;
typedef struct { uint16_t Stream, Offset; uint8_t Type, Method, Usage, UsageIndex; } S3D_VERTEXELEMENT;
typedef struct { int32_t baseVertex, numVerts, startIndex, primCount; float minX, minY, minZ, maxX, maxY, maxZ; int32_t lod[6]; int32_t flags, pad; } S3D_BATCH;
typedef struct { uint32_t X, Y, Width, Height; float MinZ, MaxZ; } S3D_VIEWPORT;
]]
local LOD_LEVELS = 6
local LOD_PIXEL_AREA = 0.15   -- треугольники мельче этой площади в пикселях не рисуются (дальний план)
local MAX_PRIMS_PER_DRAW = 60000

local HR = 'long'
local SIG = {
    Release = 'unsigned long (__stdcall*)(void*)',
    TestCooperativeLevel = HR .. '(__stdcall*)(void*)',
    CreateTexture = HR .. '(__stdcall*)(void*, unsigned, unsigned, unsigned, unsigned long, int, int, void**, void*)',
    CreateVertexBuffer = HR .. '(__stdcall*)(void*, unsigned, unsigned long, unsigned long, int, void**, void*)',
    CreateIndexBuffer = HR .. '(__stdcall*)(void*, unsigned, unsigned long, int, int, void**, void*)',
    CreateRenderTarget = HR .. '(__stdcall*)(void*, unsigned, unsigned, int, int, unsigned long, int, void**, void*)',
    CreateDepthStencilSurface = HR .. '(__stdcall*)(void*, unsigned, unsigned, int, int, unsigned long, int, void**, void*)',
    StretchRect = HR .. '(__stdcall*)(void*, void*, const void*, void*, const void*, int)',
    SetRenderTarget = HR .. '(__stdcall*)(void*, unsigned long, void*)',
    GetRenderTarget = HR .. '(__stdcall*)(void*, unsigned long, void**)',
    SetDepthStencilSurface = HR .. '(__stdcall*)(void*, void*)',
    GetDepthStencilSurface = HR .. '(__stdcall*)(void*, void**)',
    BeginScene = HR .. '(__stdcall*)(void*)',
    EndScene = HR .. '(__stdcall*)(void*)',
    Clear = HR .. '(__stdcall*)(void*, unsigned long, const void*, unsigned long, unsigned long, float, unsigned long)',
    SetTransform = HR .. '(__stdcall*)(void*, int, const S3D_MATRIX*)',
    SetViewport = HR .. '(__stdcall*)(void*, const S3D_VIEWPORT*)',
    SetRenderState = HR .. '(__stdcall*)(void*, int, unsigned long)',
    GetRenderState = HR .. '(__stdcall*)(void*, int, unsigned long*)',
    CreateStateBlock = HR .. '(__stdcall*)(void*, int, void**)',
    SetTexture = HR .. '(__stdcall*)(void*, unsigned long, void*)',
    SetTextureStageState = HR .. '(__stdcall*)(void*, unsigned long, int, unsigned long)',
    DrawIndexedPrimitive = HR .. '(__stdcall*)(void*, int, int, unsigned, unsigned, unsigned, unsigned)',
    CreateVertexDeclaration = HR .. '(__stdcall*)(void*, const S3D_VERTEXELEMENT*, void**)',
    SetVertexDeclaration = HR .. '(__stdcall*)(void*, void*)',
    SetFVF = HR .. '(__stdcall*)(void*, unsigned long)',
    CreateVertexShader = HR .. '(__stdcall*)(void*, const unsigned long*, void**)',
    SetVertexShader = HR .. '(__stdcall*)(void*, void*)',
    SetVertexShaderConstantF = HR .. '(__stdcall*)(void*, unsigned, const float*, unsigned)',
    SetStreamSource = HR .. '(__stdcall*)(void*, unsigned, void*, unsigned, unsigned)',
    SetIndices = HR .. '(__stdcall*)(void*, void*)',
    SetPixelShader = HR .. '(__stdcall*)(void*, void*)',
    DrawPrimitiveUP = HR .. '(__stdcall*)(void*, int, unsigned, const void*, unsigned)',
    SetSamplerState = HR .. '(__stdcall*)(void*, unsigned long, int, unsigned long)',
    SB_Capture = HR .. '(__stdcall*)(void*)',
    SB_Apply = HR .. '(__stdcall*)(void*)',
    GetSurfaceLevel = HR .. '(__stdcall*)(void*, unsigned, void**)',
    Lock = HR .. '(__stdcall*)(void*, unsigned, unsigned, void**, unsigned long)',
    Unlock = HR .. '(__stdcall*)(void*)',
}
local DEV_IDX = {
    TestCooperativeLevel = 3, CreateTexture = 23, CreateVertexBuffer = 26, CreateIndexBuffer = 27,
    CreateRenderTarget = 28, CreateDepthStencilSurface = 29, StretchRect = 34, SetRenderTarget = 37,
    GetRenderTarget = 38, SetDepthStencilSurface = 39, GetDepthStencilSurface = 40, BeginScene = 41,
    EndScene = 42, Clear = 43, SetTransform = 44, SetViewport = 47, SetRenderState = 57, GetRenderState = 58,
    CreateStateBlock = 59, SetTexture = 65, SetTextureStageState = 67, SetSamplerState = 69,
    DrawPrimitiveUP = 83, DrawIndexedPrimitive = 82,
    CreateVertexDeclaration = 86, SetVertexDeclaration = 87, SetFVF = 89, CreateVertexShader = 91,
    SetVertexShader = 92, SetVertexShaderConstantF = 94, SetStreamSource = 100, SetIndices = 104,
    SetPixelShader = 107,
}

-- типы указателей на функции создаются один раз: ffi.cast со строкой сигнатуры каждый раз
-- создаёт новый C-тип, и через несколько тысяч кадров LuaJIT падает с "table overflow"
local CT = {}
for name, s in pairs(SIG) do CT[s] = ffi.typeof(s) end
local VOIDPPP = ffi.typeof('void***')
local function vfn(obj, idx, sig)
    return ffi.cast(CT[sig], ffi.cast(VOIDPPP, obj)[0][idx])
end
local function release(obj)
    if obj ~= nil then vfn(obj, 2, SIG.Release)(obj) end
end

local dev = nil   -- IDirect3DDevice9*
local D = {}      -- кэш методов устройства

local function initDevice()
    if dev ~= nil then return true end
    local p = getD3DDevicePtr()
    if not p or p == 0 then return false end
    dev = ffi.cast('void*', p)
    for name, idx in pairs(DEV_IDX) do D[name] = vfn(dev, idx, SIG[name]) end
    return true
end

-- vs_1_1: oPos = v0 * c[0..3]; oD0 = v1
local VS_CODE = ffi.new('const unsigned long[15]', {
    0xFFFE0101,
    0x0000001F, 0x80000000, 0x900F0000,
    0x0000001F, 0x8000000A, 0x900F0001,
    0x00000014, 0xC00F0000, 0x90E40000, 0xA0E40000,
    0x00000001, 0xD00F0000, 0x90E40001,
    0x0000FFFF,
})

-------------------------------------------------------------------------------
-- Данные карты
-------------------------------------------------------------------------------
local data = {
    ok = false, err = nil,
    numVerts = 0, numIndices = 0, numBatches = 0,
    batches = nil,
    hmN = 0, hmOrg = 0, hmCell = 1, height = nil, lodArea = {},
    vertOffset = 0, idxOffset = 0,
}

local settings = { radarZoom = 1.0, radarSize = 1.0, map3d = true, radar3d = true, autopilot = false, autopilotKey = 0x4A, night = true, nightBrightness = 100, wide = false,
    voice = true, voiceVolume = 80, voicePack = '', places = true, placesRadar = true, legend = true, hideCats = '' }
-- Игровые часы GTA уже учитывают установленное сервером время игрока.
data.light, data.nextClock = 0, 0
data.fx = { {'shadows','ТЕНИ ЗДАНИЙ'}, {'sunset','РАССВЕТ И ЗАКАТ'},
    {'pools','СВЕТ НА АСФАЛЬТЕ'}, {'labels','НАЗВАНИЯ РАЙОНОВ'} }
for _, opt in ipairs(data.fx) do settings[opt[1]]=true end
data.sky = {t=12, warm=0, cool=0, key=0}
function data.skyUpdate(t)
    local s=data.sky
    s.t=math.floor(t*12+.5)/12
    s.sun=settings.shadows and s.t>5.5 and s.t<19.75
    s.warm=settings.sunset and math.max(0,1-math.abs(s.t-18.75)/1.75) or 0
    s.cool=settings.sunset and math.max(0,1-math.abs(s.t-6.5)/1.7) or 0
    local time=(s.sun or s.warm>0 or s.cool>0) and s.t or 0
    s.key=table.concat({time,s.warm,s.cool,settings.pools and 1 or 0,s.sun and 1 or 0},'/')
end
function data.loadFX()
    local file=io.open(DATA_FILE:gsub('world%.bin$','sun.bin'),'rb')
    if not file then return end
    local blob=file:read(1504321);file:close()
    if not blob or #blob~=1504320 then return end
    local function section(offset,count,n,stride)
        local cells=ffi.new('int32_t[?]',count*4)
        local pts=ffi.new('float[?]',n*stride)
        local ptr=ffi.cast('const char*',blob)+offset
        ffi.copy(cells,ptr,count*16)
        ffi.copy(pts,ptr+count*16,n*stride*4)
        for j=0,count*4-1,4 do
            if cells[j+2]<0 or cells[j+3]<0 or cells[j+2]+cells[j+3]>n then return end
        end
        return {cells=cells,pts=pts,count=count}
    end
    data.roofs=section(0,606,38066,9)
    data.lamps=section(1380072,393,5898,5)
end


function data.updateClock(now)
    if now < data.nextClock then return end
    data.nextClock = now + 0.25
    local ok, h, m = pcall(getTimeOfDay)
    if not ok or type(h) ~= 'number' or type(m) ~= 'number' or
        not (h >= 0 and h < 24 and m >= 0 and m < 60) then return end
    data.clock = string.format('%02d:%02d', h, m)
    local t = h + m / 60
    data.skyUpdate(t)
    if not settings.night then data.light = 0; return end
    local f = math.max(0, math.min(1, math.max((t - 18.5) / 2, (7 - t) / 2)))
    data.light = math.floor(32 * f * f * (3 - 2*f) + 0.5)
end

local function loadHeader()
    local f = io.open(DATA_FILE, 'rb')
    if not f then return false, 'не найден файл ' .. DATA_FILE end
    local head = f:read(64)
    if not head or #head < 64 or head:sub(1, 4) ~= 'S3D4' then f:close(); return false, 'устаревший или повреждённый world.bin' end
    local hp = ffi.cast('const int32_t*', head)
    local hf = ffi.cast('const float*', head)
    data.numVerts, data.numIndices, data.numBatches = hp[2], hp[3], hp[4]
    data.hmN, data.hmOrg, data.hmCell = hp[5], hf[6], hf[7]
    if hp[1] ~= 4 or hp[15] ~= 320 then f:close(); return false, 'нужен world.bin из комплекта 3.2' end
    local size = f:seek('end')
    if not f:seek('set', 64) or data.numVerts ~= 10323220 or data.numIndices ~= 24125049
        or data.numBatches ~= 730 or data.hmN ~= 120 or data.hmCell ~= 50 or data.hmOrg ~= -3000
        or size ~= 172238962 or hp[8] ~= LOD_LEVELS then f:close(); return false, 'неверный формат world.bin' end
    for l = 0, LOD_LEVELS - 1 do data.lodArea[l] = hf[9 + l] end
    local bsz = data.numBatches * ffi.sizeof('S3D_BATCH')
    local bstr = f:read(bsz)
    if not bstr or #bstr ~= bsz then f:close(); return false, 'нет таблицы геометрии' end
    data.batches = ffi.new('S3D_BATCH[?]', data.numBatches)
    ffi.copy(data.batches, bstr, bsz)
    local nv, ni = 0, 0
    for j = 0, data.numBatches - 1 do
        local bt = data.batches[j]
        local valid = bt.baseVertex == nv and bt.startIndex == ni and bt.numVerts > 0 and bt.numVerts <= 65535
            and bt.primCount > 0 and bt.primCount <= 60000
        for l = 0, LOD_LEVELS-1 do valid = valid and bt.lod[l] >= 0 and bt.lod[l] <= bt.primCount end
        if not valid then f:close(); return false, 'ошибка блока карты ' .. j end
        nv, ni = nv + bt.numVerts, ni + bt.primCount * 3
    end
    if nv ~= data.numVerts or ni ~= data.numIndices then f:close(); return false, 'ошибка размеров карты' end
    local hsz = data.hmN * data.hmN * 4
    local hstr = f:read(hsz)
    if not hstr or #hstr ~= hsz then f:close(); return false, 'нет карты высот' end
    data.height = ffi.new('float[?]', data.hmN * data.hmN)
    ffi.copy(data.height, hstr, hsz)
    data.vertOffset = 64 + bsz + hsz
    data.idxOffset = data.vertOffset + data.numVerts * 12
    f:close()
    data.ok = true
    return true
end

local function groundZ(x, y)
    if not data.height or x ~= x or y ~= y then return 0 end   -- x ~= x: не число
    local n, c = data.hmN, data.hmCell
    local fx = (x - data.hmOrg) / c - 0.5
    local fy = (y - data.hmOrg) / c - 0.5
    local ix, iy = math.floor(fx), math.floor(fy)
    local tx, ty = fx - ix, fy - iy
    local function h(i, j)
        if i < 0 then i = 0 elseif i >= n then i = n - 1 end
        if j < 0 then j = 0 elseif j >= n then j = n - 1 end
        return data.height[j * n + i]
    end
    local z = (h(ix, iy) * (1 - tx) + h(ix + 1, iy) * tx) * (1 - ty) + (h(ix, iy + 1) * (1 - tx) + h(ix + 1, iy + 1) * tx) * ty
    return math.max(0, z)
end

-------------------------------------------------------------------------------
-- GPU-ресурсы
-------------------------------------------------------------------------------
local gpu = {
    vs = nil, decl = nil, useShader = nil,      -- переживают Reset
    vb = nil, ib = nil, uploaded = false, uploadPos = 0, uploadStage = 0, file = nil,
    rtTex = nil, rtSurf = nil, msSurf = nil, depth = nil, w = 0, h = 0, samples = 0,
    sb = nil,
    failed = nil,
}
local ppv = ffi.new('void*[1]')
-- второй набор поверхностей - картинка для радара
local radarT = { rtTex = nil, rtSurf = nil, msSurf = nil, depth = nil, w = 0, h = 0, samples = 0, sb = nil }

local function releaseTarget(t)
    release(t.rtSurf); t.rtSurf = nil
    release(t.rtTex); t.rtTex = nil
    release(t.msSurf); t.msSurf = nil
    release(t.depth); t.depth = nil
    t.w, t.h = 0, 0
end

local function releaseDefaultPool()
    release(gpu.vb); gpu.vb = nil
    release(gpu.ib); gpu.ib = nil
    releaseTarget(gpu)
    releaseTarget(radarT)
    release(gpu.sb); gpu.sb = nil
    release(radarT.sb); radarT.sb = nil
    if gpu.chunks then
        for _, c in ipairs(gpu.chunks) do release(c.vb); release(c.ib) end
        gpu.chunks, gpu.segs, data.stage = nil, nil, nil
    end
    gpu.uploaded = false; gpu.uploadPos = 0; gpu.uploadStage = 0
    if gpu.file then gpu.file:close(); gpu.file = nil end
    gpu.w, gpu.h = 0, 0
end

local function releaseAll()
    releaseDefaultPool()
    release(gpu.vs); gpu.vs = nil
    release(gpu.decl); gpu.decl = nil
    gpu.useShader = nil
end

local function ensureShader()
    if gpu.useShader ~= nil then return end
    gpu.useShader = false
    if D.CreateVertexShader(dev, VS_CODE, ppv) >= 0 then
        gpu.vs = ppv[0]
        local el = ffi.new('S3D_VERTEXELEMENT[3]')
        el[0].Stream, el[0].Offset, el[0].Type, el[0].Method, el[0].Usage, el[0].UsageIndex = 0, 0, 7, 0, 0, 0   -- D3DDECLTYPE_SHORT4 (= 7) POSITION
        el[1].Stream, el[1].Offset, el[1].Type, el[1].Method, el[1].Usage, el[1].UsageIndex = 0, 8, 4, 0, 10, 0  -- D3DCOLOR COLOR
        el[2].Stream, el[2].Offset, el[2].Type, el[2].Method, el[2].Usage, el[2].UsageIndex = 0xFF, 0, 17, 0, 0, 0
        if D.CreateVertexDeclaration(dev, el, ppv) >= 0 then
            gpu.decl = ppv[0]
            gpu.useShader = true
        else
            release(gpu.vs); gpu.vs = nil
        end
    end
end

local function batchDequant(bt)
    local sx, sy, sz = (bt.maxX - bt.minX) / 65534, (bt.maxY - bt.minY) / 65534, (bt.maxZ - bt.minZ) / 65534
    if sx < 1e-4 then sx = 1e-4 end
    if sy < 1e-4 then sy = 1e-4 end
    if sz < 1e-4 then sz = 1e-4 end
    return sx, sy, sz, bt.minX + 32767 * sx, bt.minY + 32767 * sy, bt.minZ + 32767 * sz
end

-- ModernCore (DirectX 11) не выполняет SHADEMODE FLAT: цвет плывёт по грани.
-- Для него у каждой грани все три вершины получают её цвет.
do
pcall(ffi.cdef, [[
void* __stdcall GetCurrentProcess(void);
int __stdcall K32EnumProcessModules(void*, void**, unsigned long, unsigned long*);
unsigned long __stdcall GetModuleFileNameA(void*, char*, unsigned long);
]])
function data.noFlatShading()
    local ok, found = pcall(function()
        local mods, need, name = ffi.new('void*[1024]'), ffi.new('unsigned long[1]'), ffi.new('char[520]')
        if ffi.C.K32EnumProcessModules(ffi.C.GetCurrentProcess(), mods, 4096, need) == 0 then return false end
        for i = 0, math.min(1024, tonumber(need[0]) / 4) - 1 do
            local n = ffi.C.GetModuleFileNameA(mods[i], name, 519)
            local file = ffi.string(name, n):lower():match('[^\\]*$')
            if file:find('moderncore', 1, true) then return true end
        end
        return false
    end)
    return ok and found
end

local CHUNK_V, CHUNK_I = 700000, 2400000   -- вершин и индексов в одном буфере
local HASH = 262144
function data.makeBuffer(index, src, bytes)
    local hr
    if index then hr = D.CreateIndexBuffer(dev, bytes, 8, 101, 0, ppv, nil)
    else hr = D.CreateVertexBuffer(dev, bytes, 8, 0, 0, ppv, nil) end
    if hr < 0 then gpu.failed = 'не удалось создать буфер карты'; return nil end
    local buf = ppv[0]
    if vfn(buf, 11, SIG.Lock)(buf, 0, bytes, ppv, 0) < 0 then
        release(buf); gpu.failed = 'Lock'; return nil
    end
    ffi.copy(ppv[0], src, bytes)
    vfn(buf, 12, SIG.Unlock)(buf)
    return buf
end
local function flushChunk(s)
    if s.ni == 0 then return true end
    local vb = data.makeBuffer(false, s.v, s.nv * 12)
    if not vb then return false end
    local ib = data.makeBuffer(true, s.i, s.ni * 2)
    if not ib then release(vb); return false end
    gpu.chunks[#gpu.chunks + 1] = { vb = vb, ib = ib }
    s.nv, s.ni = 0, 0
    return true
end
-- грани t0.. блока в текущий отрезок (не больше 65535 вершин); возвращает следующую грань
local function fill(s, sv, si, t0, t1, flat)
    local dv, di, keyA, keyB, keyC = s.v, s.i, s.a, s.b, s.c
    local slot, stamp = s.slot, s.stamp
    s.mark = s.mark + 1
    local mark, base, n, ni, t = s.mark, s.nv, 0, s.ni, t0
    while t < t1 and n <= 65532 do
        local col = sv[si[t * 3] * 3 + 2]
        for k = t * 3, t * 3 + 2 do
            local q = si[k] * 3
            local a, b = sv[q], sv[q + 1]
            local c = flat and col or sv[q + 2]
            local h = bit.bxor(a, bit.rol(b, 9), bit.rol(c, 19))
            h = bit.bxor(h, bit.rshift(h, 15), bit.rol(h, 7))
            h = bit.band(h, HASH - 1)
            while stamp[h] == mark and not (keyA[slot[h]] == a and keyB[slot[h]] == b and keyC[slot[h]] == c) do
                h = bit.band(h + 1, HASH - 1)
            end
            if stamp[h] ~= mark then
                stamp[h], slot[h] = mark, n
                keyA[n], keyB[n], keyC[n] = a, b, c
                local d = (base + n) * 3
                dv[d], dv[d + 1], dv[d + 2] = a, b, c
                n = n + 1
            end
            di[ni] = slot[h]
            ni = ni + 1
        end
        t = t + 1
    end
    s.nv, s.ni = base + n, ni
    return t, n
end
function data.uploadExpanded()
    local s = data.stage
    if not s then
        gpu.file = io.open(DATA_FILE, 'rb')
        if not gpu.file then gpu.failed = 'не открыть world.bin'; return false end
        s = { v = ffi.new('int32_t[?]', CHUNK_V * 3), i = ffi.new('uint16_t[?]', CHUNK_I),
            a = ffi.new('int32_t[65536]'), b = ffi.new('int32_t[65536]'), c = ffi.new('int32_t[65536]'),
            slot = ffi.new('int32_t[?]', HASH), stamp = ffi.new('int32_t[?]', HASH),
            mark = 0, nv = 0, ni = 0, batch = 0 }
        data.stage, gpu.chunks, gpu.segs = s, {}, {}
    end
    local stop = os.clock() + .008
    repeat
        local b = s.batch
        if b >= data.numBatches then
            if not flushChunk(s) then return false end
            gpu.file:close(); gpu.file, data.stage = nil, nil
            gpu.uploaded = true
            collectgarbage()
            print('[SA 3D Map] ModernCore: ' .. #gpu.chunks .. ' buffers, own smoothing')
            return true
        end
        local bt = data.batches[b]
        gpu.file:seek('set', data.vertOffset + bt.baseVertex * 12)
        local vs = gpu.file:read(bt.numVerts * 12)
        gpu.file:seek('set', data.idxOffset + bt.startIndex * 2)
        local is = gpu.file:read(bt.primCount * 6)
        if not vs or not is or #vs < bt.numVerts * 12 or #is < bt.primCount * 6 then
            gpu.failed = 'world.bin обрезан'; return false
        end
        local sv, si = ffi.cast('const int32_t*', vs), ffi.cast('const uint16_t*', is)
        local segs, t = {}, 0
        while t < bt.primCount do
            if s.nv + 65536 > CHUNK_V or s.ni + (bt.primCount - t) * 3 > CHUNK_I then
                if not flushChunk(s) then return false end
            end
            local seg = { chunk = #gpu.chunks + 1, base = s.nv, start = s.ni, from = t }
            t, seg.n = fill(s, sv, si, t, bt.primCount, bt.flags ~= 13)
            seg.to = t
            segs[#segs + 1] = seg
        end
        gpu.segs[b] = segs
        s.batch, gpu.uploadPos = b + 1, b + 1
    until os.clock() >= stop
    return false
end
-- грани [from, from+count) блока b
function data.drawExpanded(b, from, count)
    local last = from + count
    for _, seg in ipairs(gpu.segs[b]) do
        local u, v = math.max(from, seg.from), math.min(last, seg.to)
        if v > u then
            if data.boundChunk ~= seg.chunk then
                data.boundChunk = seg.chunk
                local c = gpu.chunks[seg.chunk]
                D.SetStreamSource(dev, 0, c.vb, 0, 12)
                D.SetIndices(dev, c.ib)
            end
            D.DrawIndexedPrimitive(dev, 4, seg.base, 0, seg.n, seg.start + (u - seg.from) * 3, v - u)
        end
    end
end
end

-- создаёт буферы и постепенно заливает геометрию (по UPLOAD_BYTES_PER_FRAME за кадр)
local function uploadStep()
    if gpu.uploaded then return true end
    ensureShader()
    if gpu.expand == nil then gpu.expand = gpu.useShader and data.noFlatShading() or false end
    if gpu.expand then return data.uploadExpanded() end
    local stride = gpu.useShader and 12 or 16
    if gpu.vb == nil then
        if D.CreateVertexBuffer(dev, data.numVerts * stride, 8, gpu.useShader and 0 or 0x42, 0, ppv, nil) < 0 then
            gpu.failed = 'не удалось создать вершинный буфер (' .. math.floor(data.numVerts * stride / 1048576) .. ' МБ)'
            return false
        end
        gpu.vb = ppv[0]
        if D.CreateIndexBuffer(dev, data.numIndices * 2, 8, 101, 0, ppv, nil) < 0 then
            gpu.failed = 'не удалось создать индексный буфер'
            return false
        end
        gpu.ib = ppv[0]
        gpu.file = io.open(DATA_FILE, 'rb')
        if not gpu.file then gpu.failed = 'не открыть world.bin'; return false end
        if not gpu.file:seek("set", data.vertOffset) then gpu.failed = "world.bin: чтение"; return false end
        gpu.uploadStage, gpu.uploadPos = 0, 0
    end
    local budget = UPLOAD_BYTES_PER_FRAME
    local vlock, vunlock = vfn(gpu.vb, 11, SIG.Lock), vfn(gpu.vb, 12, SIG.Unlock)
    local ilock, iunlock = vfn(gpu.ib, 11, SIG.Lock), vfn(gpu.ib, 12, SIG.Unlock)
    while budget > 0 do
        if gpu.uploadStage == 0 then
            local b = gpu.uploadPos
            if b >= data.numBatches then
                gpu.uploadStage, gpu.uploadPos = 1, 0
            else
                local bt = data.batches[b]
                local n = bt.numVerts
                local s = gpu.file:read(n * 12)
                if not s or #s < n * 12 then gpu.failed = 'world.bin обрезан'; return false end
                if vlock(gpu.vb, bt.baseVertex * stride, n * stride, ppv, 0) < 0 then gpu.failed = 'Lock VB'; return false end
                if gpu.useShader then
                    ffi.copy(ppv[0], s, n * 12)
                else
                    -- без шейдера: распаковка в float XYZ + цвет
                    local src = ffi.cast('const int16_t*', s)
                    local srcc = ffi.cast('const uint32_t*', s)
                    local dst = ffi.cast('float*', ppv[0])
                    local dstc = ffi.cast('uint32_t*', ppv[0])
                    local sx, sy, sz, ox, oy, oz = batchDequant(bt)
                    for i = 0, n - 1 do
                        dst[i * 4] = ox + src[i * 6] * sx
                        dst[i * 4 + 1] = oy + src[i * 6 + 1] * sy
                        dst[i * 4 + 2] = oz + src[i * 6 + 2] * sz
                        dstc[i * 4 + 3] = srcc[i * 3 + 2]
                    end
                end
                vunlock(gpu.vb)
                budget = budget - n * 12
                gpu.uploadPos = b + 1
            end
        elseif gpu.uploadStage == 1 then
            local total = data.numIndices * 2
            local pos = gpu.uploadPos
            if pos >= total then
                gpu.uploadStage = 2
            else
                local n = math.min(total - pos, 4 * 1024 * 1024)
                local s = gpu.file:read(n)
                if not s or #s < n then gpu.failed = 'world.bin обрезан'; return false end
                if ilock(gpu.ib, pos, n, ppv, 0) < 0 then gpu.failed = 'Lock IB'; return false end
                ffi.copy(ppv[0], s, n)
                iunlock(gpu.ib)
                gpu.uploadPos = pos + n
                budget = budget - n
            end
        else
            gpu.file:close(); gpu.file = nil
            gpu.uploaded = true
            collectgarbage()
            return true
        end
    end
    return false
end

local function uploadProgress()
    if gpu.uploaded then return 1 end
    if gpu.expand then return gpu.uploadPos / data.numBatches end
    local vbytes, ibytes = data.numVerts * 12, data.numIndices * 2
    local done = 0
    if gpu.uploadStage == 0 then
        local b = gpu.uploadPos
        if b > 0 and b <= data.numBatches then
            local bt = data.batches[b - 1]
            done = (bt.baseVertex + bt.numVerts) * 12
        end
    else
        done = vbytes + math.min(gpu.uploadPos, ibytes)
    end
    return done / math.max(1, vbytes + ibytes)
end

-- ModernCore не сглаживает отдельные поверхности (4x MSAA там не действует), поэтому с ним
-- картинка рисуется вдвое крупнее, а ImGui уменьшает её с усреднением четырёх точек
function data.superSize(w, h)
    if not gpu.expand or data.noSuper then return w, h end
    local f = w * h * 4 <= 15000000 and 2 or 1.5
    return math.floor(w * f), math.floor(h * f)
end
-- t: gpu (большая карта) или radarT
local function ensureTargets(t, w, h)
    if t.rtTex ~= nil and t.w == w and t.h == h then return true end
    releaseTarget(t)
    if D.CreateTexture(dev, w, h, 1, 1, 21, 0, ppv, nil) < 0 then gpu.failed = 'CreateTexture'; return false end
    t.rtTex = ppv[0]
    if vfn(t.rtTex, 18, SIG.GetSurfaceLevel)(t.rtTex, 0, ppv) < 0 then gpu.failed = 'GetSurfaceLevel'; return false end
    t.rtSurf = ppv[0]
    t.samples = 0
    for _, ms in ipairs(gpu.expand and {} or { 4, 2 }) do
        if D.CreateRenderTarget(dev, w, h, 21, ms, 0, 0, ppv, nil) >= 0 then
            local surf = ppv[0]
            local okDepth = false
            for _, fmt in ipairs({ 75, 77, 80 }) do
                if D.CreateDepthStencilSurface(dev, w, h, fmt, ms, 0, 1, ppv, nil) >= 0 then
                    t.depth = ppv[0]; t.stencil = (fmt == 75); okDepth = true; break
                end
            end
            if okDepth then t.msSurf = surf; t.samples = ms; break end
            release(surf)
        end
    end
    if t.depth == nil then
        for _, fmt in ipairs({ 75, 77, 80 }) do
            if D.CreateDepthStencilSurface(dev, w, h, fmt, 0, 0, 1, ppv, nil) >= 0 then t.depth = ppv[0]; t.stencil = (fmt == 75); break end
        end
        if t.depth == nil then gpu.failed = 'CreateDepthStencilSurface'; return false end
    end
    t.w, t.h = w, h
    return true
end

-------------------------------------------------------------------------------
-- Камера
-------------------------------------------------------------------------------
local view = { x = 0, y = 0, z = 0, yaw = DEFAULT_YAW, tilt = DEFAULT_TILT, ppm = 2.5 }
-- параметры, с которыми отрисована текущая картинка (по ним же рисуются метки)
-- зоны банд (заполняются событиями SA-MP, рисуются на карте и на радаре)
local zones = {}
-- значки сервера: модуль значков (ниже) заполняет, радар рисует
local radarIcons = {}
local shot = { valid = false, x = 0, y = 0, z = 0, yaw = 0, tilt = 90, ppm = 1, w = 0, h = 0 }
local request = nil   -- что отрисовать в следующем Present

local function projector(p)
    local yaw, tilt = math.rad(p.yaw), math.rad(p.tilt)
    return math.cos(yaw), math.sin(yaw), math.cos(tilt), math.sin(tilt)
end

-- мир -> пиксели холста (0..w, 0..h)
local function worldToCanvas(p, x, y, z)
    local cs, sn, ct, st = projector(p)
    local dx, dy, dz = x - p.x, y - p.y, (z or p.z) - p.z
    local rx, ry = dx * cs - dy * sn, dx * sn + dy * cs
    return p.w / 2 + rx * p.ppm, p.h / 2 - (ry * st + dz * ct) * p.ppm
end

-- пиксели холста -> точка на земле (итерации по карте высот)
local function canvasToGround(p, sx, sy)
    local cs, sn, ct, st = projector(p)
    local rx = (sx - p.w / 2) / p.ppm
    local v = (p.h / 2 - sy) / p.ppm
    local z = p.z
    local x, y
    for _ = 1, 10 do
        local ry = (v - (z - p.z) * ct) / math.max(st, 0.05)
        x = p.x + rx * cs + ry * sn
        y = p.y - rx * sn + ry * cs
        local nz = groundZ(x, y)
        if math.abs(nz - z) < 0.2 then z = nz; break end
        z = z + (nz - z) * 0.7
    end
    return x, y, z
end

-- матрица мир -> clip (D3D: v * M); M[строка][столбец], строки = x, y, z, 1
-- третий столбец - "сырая" глубина в метрах; fitDepth потом сжимает её в 0..1 по видимым батчам
local function viewProj(p)
    local cs, sn, ct, st = projector(p)
    local A, B = p.ppm / (p.w / 2), p.ppm / (p.h / 2)
    local r0 = -p.x * sn - p.y * cs
    return {
        { A * cs, B * st * sn, ct * sn, 0 },
        { -A * sn, B * st * cs, ct * cs, 0 },
        { 0, B * ct, -st, 0 },
        { A * (-p.x * cs + p.y * sn), B * (st * r0 - ct * p.z), ct * r0 + st * p.z, 1 },
    }
end

local function fitDepth(M, dmin, dmax)
    local span = math.max(1, dmax - dmin) * 1.02
    local d0 = dmin - span * 0.01
    for r = 1, 3 do M[r][3] = M[r][3] / span end
    M[4][3] = (M[4][3] - d0) / span
end

-------------------------------------------------------------------------------
-- Рендер (в onD3DPresent)
-------------------------------------------------------------------------------
local constBuf = ffi.new('float[16]')
local matBuf = ffi.new('S3D_MATRIX')
local idMat = ffi.new('S3D_MATRIX')
for i = 0, 15 do idMat.m[i] = (i % 5 == 0) and 1 or 0 end
local savedRT, savedDS = ffi.new('void*[1]'), ffi.new('void*[1]')
local CLEAR_COLOR = 0xFF7495A5
local stats = { batches = 0, prims = 0 }

-- видим ли батч; заодно диапазон его глубины
local function batchVisible(M, bt)
    -- Проекция центра и полуразмеров AABB вместо восьми углов
    local x,y,z = (bt.minX+bt.maxX)*.5, (bt.minY+bt.maxY)*.5, (bt.minZ+bt.maxZ)*.5
    local dx,dy,dz = bt.maxX-x, bt.maxY-y, bt.maxZ-z
    local a,b,c,d = M[1],M[2],M[3],M[4]
    local abs = math.abs
    for k=1,2 do
        local dist = abs(x*a[k]+y*b[k]+z*c[k]+d[k])
        if dist > 1+dx*abs(a[k])+dy*abs(b[k])+dz*abs(c[k]) then return false end
    end
    local center = x*a[3]+y*b[3]+z*c[3]+d[3]
    local radius = dx*abs(a[3])+dy*abs(b[3])+dz*abs(c[3])
    return true, center-radius, center+radius
end

-- сколько треугольников батча рисовать при данном масштабе (они отсортированы по убыванию площади)
local function lodPrims(bt, ppm)
    local px = ppm * ppm
    for l = LOD_LEVELS - 1, 0, -1 do
        if data.lodArea[l] * px <= LOD_PIXEL_AREA then return bt.lod[l] end
    end
    return bt.primCount
end

local viewport = ffi.new('S3D_VIEWPORT')
local visible = {}

local function setStates()
    local rs = D.SetRenderState
    rs(dev, 7, 1)      -- ZENABLE
    rs(dev, 14, 1)     -- ZWRITEENABLE
    rs(dev, 23, 4)     -- ZFUNC LESSEQUAL
    rs(dev, 22, 1)     -- CULLMODE NONE
    rs(dev, 8, 3)      -- FILLMODE SOLID
    rs(dev, 9, 1)      -- SHADEMODE FLAT (цвет грани = цвет первой вершины)
    rs(dev, 195, 0)    -- DEPTHBIAS
    rs(dev, 175, 0)    -- SLOPESCALEDEPTHBIAS
    rs(dev, 137, 0)    -- LIGHTING
    rs(dev, 27, 0)     -- ALPHABLENDENABLE
    rs(dev, 15, 0)     -- ALPHATESTENABLE
    rs(dev, 28, 0)     -- FOGENABLE
    rs(dev, 52, 0)     -- STENCILENABLE
    rs(dev, 174, 0)    -- SCISSORTESTENABLE
    rs(dev, 168, 7)    -- оставляем альфу непрозрачной после Clear
    rs(dev, 194, 0)    -- SRGBWRITEENABLE
    rs(dev, 161, 1)    -- MULTISAMPLEANTIALIAS
    rs(dev, 136, 1)    -- CLIPPING
    rs(dev, 152, 0)    -- CLIPPLANEENABLE
    rs(dev, 29, 0)     -- SPECULARENABLE
    rs(dev, 141, 1)    -- COLORVERTEX
    rs(dev, 145, 1)    -- DIFFUSEMATERIALSOURCE = COLOR1
    rs(dev, 151, 0)    -- VERTEXBLEND
    local tss = D.SetTextureStageState
    tss(dev, 0, 1, 2)  -- COLOROP SELECTARG1
    tss(dev, 0, 2, 0)  -- COLORARG1 DIFFUSE
    tss(dev, 0, 4, 2)  -- ALPHAOP SELECTARG1
    tss(dev, 0, 5, 0)  -- ALPHAARG1 DIFFUSE
    tss(dev, 1, 1, 1)  -- stage1 COLOROP DISABLE
    tss(dev, 1, 4, 1)  -- stage1 ALPHAOP DISABLE
    D.SetTexture(dev, 0, nil)
    D.SetPixelShader(dev, nil)
end

function data.argbColor(r, g, b, a)
    local v = bit.bor(bit.lshift(a, 24), bit.lshift(r, 16), bit.lshift(g, 8), b)
    if v < 0 then v = v + 4294967296 end
    return v
end

data.zoneRevision = 0
-- Consistent overlap order across the atlas, 3D view and both radar styles.
function data.orderedZones()
    if data.orderRevision ~= data.zoneRevision then
        local list = {}
        for i=0,1023 do
            if zones[i] then list[#list+1]=zones[i] end
        end
        data.zoneList, data.orderRevision = list, data.zoneRevision
    end
    return ipairs(data.zoneList)
end
do
local buffer=ffi.new('float[?]',24*3*600)
local color=ffi.cast('uint32_t*',buffer)
local prism=ffi.new('float[18]')
local order=ffi.new('int[24]',{0,1,2, 5,4,3, 0,3,4,0,4,1, 1,4,5,1,5,2, 2,5,3,2,3,0})
local circle={}
for i=0,16 do circle[i]={math.cos(i*math.pi/8),math.sin(i*math.pi/8)} end
local function setup(M,fvf)
    D.SetVertexShader(dev,nil)
    D.SetFVF(dev,fvf)
    for i=0,15 do matBuf.m[i]=M[math.floor(i/4)+1][i%4+1] end
    D.SetTransform(dev,256,idMat);D.SetTransform(dev,2,idMat);D.SetTransform(dev,3,matBuf)
    local rs=D.SetRenderState
    rs(dev,14,0);rs(dev,22,1);rs(dev,23,4);rs(dev,168,7)
    rs(dev,27,1);rs(dev,19,5);rs(dev,20,6)
end
local function nearby(group,M,pad,draw)
    local c=group.cells
    for k=0,group.count*4-1,4 do
        local x,y=c[k]*200+100,c[k+1]*200+100
        local u=x*M[1][1]+y*M[2][1]+M[4][1]
        local v=x*M[1][2]+y*M[2][2]+M[4][2]
        if math.abs(u)<1+pad*math.abs(M[1][1]) + pad*math.abs(M[2][1])
            and math.abs(v)<1+pad*(math.abs(M[1][2])+math.abs(M[2][2]))+550*math.abs(M[3][2]) then
            draw(group.pts,c[k+2],c[k+3])
        end
    end
end
function data.cast(p,M)
    local rs,tss=D.SetRenderState,D.SetTextureStageState
    local s=data.sky
    local a=(s.t-5.5)*math.pi/14.25
    local dx,dy=-math.cos(a)*1.55/(.55+math.sin(a)),.32+.23*math.sin(a)
    setup(M,2)
    D.Clear(dev,0,nil,4,0,1,0)
    rs(dev,168,0);rs(dev,27,0);rs(dev,52,1);rs(dev,185,0)
    rs(dev,53,1);rs(dev,54,1);rs(dev,56,8);rs(dev,58,255);rs(dev,59,255)
    tss(dev,0,1,2);tss(dev,0,2,3);tss(dev,0,5,3)
    -- Замкнутые призмы от крыш. Считаем входы и выходы до видимой поверхности.
    local n=0
    local function flush()
        if n==0 then return end
        rs(dev,22,2);rs(dev,55,7);D.DrawPrimitiveUP(dev,4,n/9,buffer,12)
        rs(dev,22,3);rs(dev,55,8);D.DrawPrimitiveUP(dev,4,n/9,buffer,12)
        n=0
    end
    nearby(data.roofs,M,850,function(src,start,count)
        for k=start*9,(start+count)*9-1,9 do
            for j=0,6,3 do
                local x,y,z=src[k+j],src[k+j+1],src[k+j+2]-.16
                local h=math.min(z+28,270)
                prism[j],prism[j+1],prism[j+2]=x,y,z
                prism[j+9],prism[j+10],prism[j+11]=x+h*dx,y+h*dy,z-h
            end
            local left,right,up,down=true,true,true,true
            for j=0,15,3 do
                local x,y,z=prism[j],prism[j+1],prism[j+2]
                local u=x*M[1][1]+y*M[2][1]+M[4][1]
                local v=x*M[1][2]+y*M[2][2]+z*M[3][2]+M[4][2]
                left,right,up,down=left and u< -1,right and u>1,up and v>1,down and v< -1
            end
            if not (left or right or up or down) then
            for j=0,23 do
                local u=order[j]*3
                buffer[n],buffer[n+1],buffer[n+2]=prism[u],prism[u+1],prism[u+2]
                n=n+3
            end
            if n>=43200 then flush() end
            end
        end
    end)
    flush()
    rs(dev,22,1);rs(dev,55,1);rs(dev,56,6);rs(dev,57,0)
    rs(dev,168,7);rs(dev,27,1);rs(dev,23,8)
    local alpha=math.floor(69*math.min(1,math.sin(a)*4))
    rs(dev,60,data.argbColor(31,38,60,alpha))
    D.SetFVF(dev,4)
    for i=0,3 do
        buffer[4*i],buffer[4*i+1],buffer[4*i+2],buffer[4*i+3]=(i%2)*(p.sw or p.w)-.5,math.floor(i/2)*(p.sh or p.h)-.5,0,1
    end
    D.DrawPrimitiveUP(dev,5,2,buffer,16)
    rs(dev,23,4);rs(dev,52,0)
end
-- Зоны банд объёмом: красится только то, что стоит внутри зоны.
local BOX=ffi.new('int[36]',{0,2,1,1,2,3, 4,5,6,5,7,6, 0,1,4,1,5,4, 2,6,3,3,6,7, 0,4,2,2,4,6, 1,3,5,3,7,5})
local LOW,HIGH=-120,620
local function zoneSeen(z,M)
    local x,y,dx,dy=(z.x0+z.x1)*.5,(z.y0+z.y1)*.5,(z.x1-z.x0)*.5,(z.y1-z.y0)*.5
    local h,dh=(LOW+HIGH)*.5,(HIGH-LOW)*.5
    for k=1,2 do
        if math.abs(x*M[1][k]+y*M[2][k]+h*M[3][k]+M[4][k])>1+dx*math.abs(M[1][k])+dy*math.abs(M[2][k])+dh*math.abs(M[3][k]) then return false end
    end
    local c=x*M[1][3]+y*M[2][3]+h*M[3][3]+M[4][3]
    local r=dx*math.abs(M[1][3])+dy*math.abs(M[2][3])+dh*math.abs(M[3][3])
    return true,c-r,c+r
end
-- зоны в кадре и диапазон их глубины: объём не должен обрезаться ближней плоскостью
function data.zoneRange(M,dmin,dmax)
    local list={}
    for _,z in data.orderedZones() do
        local seen,u,v=zoneSeen(z,M)
        if seen then
            list[#list+1]=z
            dmin,dmax=math.min(dmin,u-4),math.max(dmax,v+4)
        end
    end
    return list,dmin,dmax
end
function data.zonePass(p,M,list,blink)
    local rs,tss=D.SetRenderState,D.SetTextureStageState
    local groups,order={},{}
    for _,z in ipairs(list) do
        local c=(blink and z.flash) or z
        if c.a>0 then
            local g=groups[c.abgr]
            if not g then g={c=c};groups[c.abgr]=g;order[#order+1]=g end
            g[#g+1]=z
        end
    end
    if #order==0 then return end
    D.Clear(dev,0,nil,4,0,1,0)
    local n=0
    local function flush()
        if n==0 then return end
        rs(dev,22,2);rs(dev,55,7);D.DrawPrimitiveUP(dev,4,n/9,buffer,12)
        rs(dev,22,3);rs(dev,55,8);D.DrawPrimitiveUP(dev,4,n/9,buffer,12)
        n=0
    end
    local function box(x0,y0,x1,y1)
        for j=0,35 do
            local k=BOX[j]
            buffer[n]=bit.band(k,1)==0 and x0 or x1
            buffer[n+1]=bit.band(k,2)==0 and y0 or y1
            buffer[n+2]=k<4 and LOW or HIGH
            n=n+3
        end
        if n>=43000 then flush() end
    end
    local function begin()
        setup(M,2)
        rs(dev,168,0);rs(dev,27,0);rs(dev,52,1);rs(dev,185,0)
        rs(dev,53,1);rs(dev,54,1);rs(dev,56,8);rs(dev,58,255);rs(dev,59,255)
        tss(dev,0,1,2);tss(dev,0,2,3);tss(dev,0,4,2);tss(dev,0,5,3)
    end
    local function paint(argb)
        flush()
        rs(dev,22,1);rs(dev,55,2);rs(dev,56,6);rs(dev,57,0)
        rs(dev,168,7);rs(dev,27,1);rs(dev,23,8);rs(dev,60,argb)
        D.SetFVF(dev,4)
        for i=0,3 do
            buffer[4*i],buffer[4*i+1],buffer[4*i+2],buffer[4*i+3]=(i%2)*(p.sw or p.w)-.5,math.floor(i/2)*(p.sh or p.h)-.5,0,1
        end
        D.DrawPrimitiveUP(dev,5,2,buffer,16)
        rs(dev,23,4);rs(dev,52,0)
    end
    for _,g in ipairs(order) do
        begin()
        for _,z in ipairs(g) do box(z.x0,z.y0,z.x1,z.y1) end
        paint(data.argbColor(g.c.r,g.c.g,g.c.b,math.min(p.zoneCap or 255,g.c.a)))
    end
    if p.radar then return end
    local w=.7/p.ppm
    begin()
    for _,g in ipairs(order) do
        for _,z in ipairs(g) do
            box(z.x0-w,z.y0-w,z.x0+w,z.y1+w);box(z.x1-w,z.y0-w,z.x1+w,z.y1+w)
            box(z.x0+w,z.y0-w,z.x1-w,z.y0+w);box(z.x0+w,z.y1-w,z.x1-w,z.y1+w)
        end
    end
    paint(data.argbColor(15,20,28,115))
end
function data.poolPass(M,night)
    local rs,tss=D.SetRenderState,D.SetTextureStageState
    setup(M,0x42)
    rs(dev,20,2);rs(dev,9,2);rs(dev,60,data.argbColor(255,255,255,math.floor(255*night)))
    tss(dev,0,1,2);tss(dev,0,2,0);tss(dev,0,5,3)
    local n=0
    local function flush()
        if n>0 then D.DrawPrimitiveUP(dev,4,n/12,buffer,16);n=0 end
    end
    nearby(data.lamps,M,115,function(src,start,count)
        for k=start*5,(start+count)*5-1,5 do
            local x,y,z,gx,gy=src[k],src[k+1],src[k+2]+.095,src[k+3],src[k+4]
            local cx=x*M[1][1]+y*M[2][1]+M[4][1]
            local cy=x*M[1][2]+y*M[2][2]+z*M[3][2]+M[4][2]
            if math.abs(cx)<1+6*(math.abs(M[1][1])+math.abs(M[2][1])) and
                math.abs(cy)<1+6*(math.abs(M[1][2])+math.abs(M[2][2])+math.abs(M[3][2])) then
            for i=0,15 do
                buffer[n],buffer[n+1],buffer[n+2],color[n+3]=x,y,z,0xff49341a
                n=n+4
                for j=i,i+1 do
                    local u,v=circle[j][1]*5.8,circle[j][2]*5.8
                    buffer[n],buffer[n+1],buffer[n+2],color[n+3]=x+u,y+v,z+gx*u+gy*v,0xff000000
                    n=n+4
                end
            end
            if n>=43008 then flush() end
            end
        end
    end)
    flush()
end
end


local function renderScene(p)
    local night = data.light / 32
    local gain = settings.nightBrightness / 100
    local r = math.floor(255 + (73 * gain - 255) * night)
    local g = math.floor(255 + (91 * gain - 255) * night)
    local blue = math.floor(255 + (129 * gain - 255) * night)
    local sky=data.sky
    local warm,cool=sky.warm,sky.cool
    r=math.floor(r*(1-.19*cool))
    g=math.floor(g*(1-.13*warm-.055*cool))
    blue=math.floor(blue*(1-.32*warm))
    local shadows=not p.radar and p.hasStencil and sky.sun and data.roofs and p.ppm>=.86
    local M = viewProj(p)
    local dmin, dmax = 1e18, -1e18
    for b = 0, data.numBatches - 1 do
        local bt = data.batches[b]
        local vis, z0, z1 = false
        if bt.flags < 11 or (night > 0 and p.ppm >= .32 and
            (bt.flags ~= 11 or (p.tilt < 86 and p.ppm >= .6))) then
            vis, z0, z1 = batchVisible(M, bt)
        end
        visible[b] = vis
        if vis then
            if z0 < dmin then dmin = z0 end
            if z1 > dmax then dmax = z1 end
        end
    end
    if dmax < dmin then dmin, dmax = 0, 1 end
    if shadows then dmin,dmax=dmin-1250,dmax+1250 end
    local zoneList
    if p.zones and p.hasStencil then zoneList,dmin,dmax=data.zoneRange(M,dmin,dmax) end
    fitDepth(M, dmin, dmax)
    viewport.X, viewport.Y, viewport.Width, viewport.Height, viewport.MinZ, viewport.MaxZ = 0, 0, p.sw or p.w, p.sh or p.h, 0, 1
    D.SetViewport(dev, viewport)
    local water = data.argbColor(math.floor(116*r/255), math.floor(149*g/255), math.floor(165*blue/255),255)
    D.Clear(dev, 0, nil, 3, water, 1.0, 0)
    setStates()
    local rs, tss = D.SetRenderState, D.SetTextureStageState
    rs(dev, 171, 1) -- BLENDOP ADD
    rs(dev, 206, 0) -- SEPARATEALPHABLENDENABLE
    rs(dev, 60, data.argbColor(r,g,blue,255))
    tss(dev,0,1,4) -- MODULATE diffuse * texture factor
    tss(dev,0,3,3)
    local layer = 0
    local stride
    if gpu.useShader then
        D.SetVertexDeclaration(dev, gpu.decl)
        D.SetVertexShader(dev, gpu.vs)
        stride = 12
    else
        D.SetVertexShader(dev, nil)
        D.SetFVF(dev, 0x42)
        for i = 0, 15 do matBuf.m[i] = M[math.floor(i / 4) + 1][i % 4 + 1] end
        D.SetTransform(dev, 256, idMat)   -- WORLD
        D.SetTransform(dev, 2, idMat)     -- VIEW
        D.SetTransform(dev, 3, matBuf)    -- PROJECTION
        stride = 16
    end
    data.boundChunk = nil
    if not gpu.expand then
        D.SetStreamSource(dev, 0, gpu.vb, 0, stride)
        D.SetIndices(dev, gpu.ib)
    end
    local nb, np = 0, 0
    for b = 0, data.numBatches - 1 do
        local bt = data.batches[b]
        local prims = visible[b] and (bt.flags >= 11 and bt.primCount or lodPrims(bt, p.ppm)) or 0
        if prims > 0 then
            if bt.flags >= 11 and layer ~= bt.flags then
                layer = bt.flags
                rs(dev, 27, 1)
                rs(dev, 19, 5) -- SRCALPHA
                rs(dev, 20, layer == 13 and 2 or 6)
                -- Повторяем треугольники окна только на совпадающей глубине
                rs(dev, 23, layer == 11 and 3 or 4)
                rs(dev, 14, layer == 12 and 1 or 0)
                rs(dev, 9, layer == 13 and 2 or 1)
                rs(dev, 60, data.argbColor(255,255,255,math.floor(night*255)))
                tss(dev,0,1,2)
                tss(dev,0,5,3)
            end
            if gpu.useShader then
                local sx, sy, sz, ox, oy, oz = batchDequant(bt)
                -- c[j] = столбец j матрицы (деквантование * M)
                for j = 1, 4 do
                    local k = (j - 1) * 4
                    constBuf[k] = sx * M[1][j]
                    constBuf[k + 1] = sy * M[2][j]
                    constBuf[k + 2] = sz * M[3][j]
                    constBuf[k + 3] = ox * M[1][j] + oy * M[2][j] + oz * M[3][j] + M[4][j]
                end
                D.SetVertexShaderConstantF(dev, 0, constBuf, 4)
            end
            local start, left = bt.startIndex, prims
            -- В world.bin 3.2 пара треугольников интерьерной воды на Z=1082.73.
            -- Пропускаем только её, сохраняя остальную воду при любом LOD.
            if bt.flags==1 and bt.startIndex==23789823 and left>598 then
                if gpu.expand then data.drawExpanded(b,0,598)
                else D.DrawIndexedPrimitive(dev,4,bt.baseVertex,0,bt.numVerts,start,598) end
                start=start+600*3
                np=np-math.min(2,left-598)
                left=left-600
            end
            if gpu.expand then
                if left > 0 then data.drawExpanded(b, (start - bt.startIndex) / 3, left) end
                left = 0
            end
            while left > 0 do
                local n = math.min(left, MAX_PRIMS_PER_DRAW)
                D.DrawIndexedPrimitive(dev, 4, bt.baseVertex, 0, bt.numVerts, start, n)
                start, left = start + n * 3, left - n
            end
            nb, np = nb + 1, np + prims
        end
    end
    if shadows then data.cast(p,M) end
    if settings.pools and data.lamps and night>0 and p.ppm>=.38 then data.poolPass(M,night) end
    if zoneList then data.zonePass(p,M,zoneList,p.blink);p.zoned=true end
    stats.batches, stats.prims = nb, np

end

-- рисует вид p в поверхности t (gpu или radarT)
local function renderTo(t, p)
    p.sw, p.sh = p.w, p.h
    if p.super ~= false then p.sw, p.sh = data.superSize(p.w, p.h) end
    if not ensureTargets(t, p.sw, p.sh) then
        if p.sw == p.w then return false end
        -- не хватило видеопамяти: обычный размер
        data.noSuper, gpu.failed = true, nil
        print('[SA 3D Map] no memory for smoothing')
        p.sw, p.sh = p.w, p.h
        if not ensureTargets(t, p.w, p.h) then return false end
    end
    p.hasStencil = p.hasStencil and t.stencil == true
    if gpu.sb == nil then
        if D.CreateStateBlock(dev, 1, ppv) < 0 then gpu.failed = 'CreateStateBlock'; return false end
        gpu.sb = ppv[0]
    end
    vfn(gpu.sb, 4, SIG.SB_Capture)(gpu.sb)
    savedRT[0], savedDS[0] = nil, nil
    if D.GetRenderTarget(dev, 0, savedRT) < 0 then error('GetRenderTarget') end
    D.GetDepthStencilSurface(dev, savedDS)   -- может не быть - тогда nil
    local began = false
    -- всё, что меняет поверхности устройства, - под pcall: при любой ошибке игре
    -- возвращаются её поверхности и состояние, иначе она рисует в нашу текстуру и "застывает"
    local ok, err = pcall(function()
        if D.SetRenderTarget(dev, 0, t.msSurf ~= nil and t.msSurf or t.rtSurf) < 0 then error('SetRenderTarget') end
        if D.SetDepthStencilSurface(dev, t.depth) < 0 then error('SetDepthStencilSurface') end
        began = D.BeginScene(dev) >= 0
        renderScene(p)
    end)
    if began then D.EndScene(dev) end
    if ok and t.msSurf ~= nil then D.StretchRect(dev, t.msSurf, nil, t.rtSurf, nil, 0) end
    D.SetRenderTarget(dev, 0, savedRT[0])
    D.SetDepthStencilSurface(dev, savedDS[0])
    release(savedRT[0]); savedRT[0] = nil
    release(savedDS[0]); savedDS[0] = nil
    vfn(gpu.sb, 5, SIG.SB_Apply)(gpu.sb)
    if not ok then error(err, 0) end
    return true
end

-------------------------------------------------------------------------------
-- Радар: игра рисует на радаре нашу карту вместо своих квадратиков
-------------------------------------------------------------------------------
-- GTA SA 1.0 US (проверено по gta_sa.exe):
--   CRadar::DrawMap заканчивается "jmp CRadar::DrawRadarMap" (0x586D4E -> 0x586880);
--   мир -> радар: ((p - origin) / range) повернуть на cachedSin/cachedCos;
--   CRadar::TransformRadarPointToScreenSpace(out, in) = 0x583480.
ffi.cdef[[
typedef struct { float x, y; } S3D_V2;
typedef struct { float x, y, z, rhw; uint32_t color; float u, v; } S3D_TLV;
]]
local RADAR_JMP_AT, RADAR_MAP_FN, RADAR_MASK_FN, RADAR_TO_SCREEN_FN = 0x586D4E, 0x586880, 0x585700, 0x583480
local R_COS, R_SIN, R_RANGE, R_ORG_X, R_ORG_Y = 0xBA8308, 0xBA830C, 0xBA8314, 0xBAA248, 0xBAA24C
local radar = {
    hooked = false, status = 'off', cb = nil, origRel = nil,
    lastCall = -1, ready = false,
    shot = { x = 0, y = 0, c = 1, s = 0, range = 1 },
}
local RADAR_SEG = 64
local radarFan = ffi.new('S3D_TLV[?]', RADAR_SEG + 2)
local ROUTE_MAX_V = 6 * 512
local routeVerts = ffi.new('S3D_TLV[?]', ROUTE_MAX_V)
local v2in, v2out = ffi.new('S3D_V2'), ffi.new('S3D_V2')
local radarToScreen = ffi.cast('void(__cdecl*)(S3D_V2*, const S3D_V2*)', RADAR_TO_SCREEN_FN)
local drawRadarMapOrig = ffi.cast('void(__cdecl*)(void)', RADAR_MAP_FN)
local drawRadarMask = ffi.cast('void(__cdecl*)(void)', RADAR_MASK_FN)
local F32P = ffi.typeof('float*')

local function radarState()
    local c = ffi.cast(F32P, R_COS)[0]
    local s = ffi.cast(F32P, R_SIN)[0]
    local range = ffi.cast(F32P, R_RANGE)[0]
    local ox, oy = ffi.cast(F32P, R_ORG_X)[0], ffi.cast(F32P, R_ORG_Y)[0]
    return c, s, range, ox, oy
end

-- точка мира -> координаты радара (-1..1) для заданного состояния радара
local function worldToRadar(x, y, c, s, range, ox, oy)
    local xu, yu = (x - ox) / range, (y - oy) / range
    return s * yu + c * xu, c * yu - s * xu
end

-- в onD3DPresent: перерисовать картинку радара, если радар сдвинулся/повернулся
local function radarPresent()
    if not radar.hooked or os.clock() - radar.lastCall > 0.5 then return end
    local c, s, range, ox, oy = radarState()
    if not (range > 1 and range < 100000) or math.abs(c * c + s * s - 1) > 0.05 then return end
    local sh = radar.shot
    local wide=settings.wide and radar.blipsHooked or false
    local overlay = settings.wide or settings.radarSize ~= 1 or data.mcRadar or false
    if not overlay then data.radarPixels = nil end
    local blink = false
    if os.clock() % 1 < .5 then
        for _, z in data.orderedZones() do if z.flash then blink = true; break end end
    end
    if radar.ready and sh.size==(data.radarPixels or RADAR_RT) and sh.overlay==overlay and sh.zoneRevision==data.zoneRevision and sh.blink==blink and sh.wide==wide and sh.x == ox and sh.y == oy and sh.c == c and sh.s == s and sh.range == range and sh.sky == data.sky.key and sh.light == data.light and (data.light == 0 or sh.brightness == settings.nightBrightness) then return end
    local S = data.radarPixels or RADAR_RT
    local p = { radar = true, super = overlay, hasStencil = true, zones = next(zones) ~= nil, blink = blink, zoneCap = wide and 119 or 100, x = ox, y = oy, z = groundZ(ox, oy), yaw = math.deg(math.atan2(-s, c)), tilt = 90, ppm = (S / 2) / range / (wide and 1.76 or 1), w = S, h = S }
    if renderTo(radarT, p) then
        sh.overlay = overlay
        sh.wide, sh.size, sh.zoned, sh.zoneRevision, sh.blink = wide, S, p.zoned, data.zoneRevision, blink
        sh.sky, sh.light, sh.brightness = data.sky.key, data.light, settings.nightBrightness
        sh.x, sh.y, sh.c, sh.s, sh.range = ox, oy, c, s, range
        radar.ready = true
    end
end

local function onPresent()
    local p = request
    request = nil
    if radar.masked then
        -- сюда попасть нельзя: запрет снимается при рисовании иконок; на всякий случай больше не прячем
        data.radarMask(false); radar.noMask = true
        print('[SA 3D Map] radar mask was left on')
    end
    if not data.ok or gpu.failed then return end
    if not initDevice() then return end
    if D.TestCooperativeLevel(dev) ~= 0 then gpu.lost = true; return end
    gpu.lost = false
    -- геометрия заливается сразу после запуска: она нужна и радару
    if not gpu.uploaded then
        uploadStep()
        return
    end
    -- картинка уже такая - не перерисовываем (3-5 млн треугольников не нужны каждый кадр)
    if p then
        p.hasStencil = gpu.stencil ~= false
        p.zones, p.blink = next(zones) ~= nil, false
        if os.clock() % 1 < .5 then
            for _, z in data.orderedZones() do if z.flash then p.blink = true; break end end
        end
    end
    local sw, sh = 0, 0
    if p then sw, sh = data.superSize(p.w, p.h) end
    if p and not (shot.valid and shot.x == p.x and shot.y == p.y and shot.z == p.z and shot.yaw == p.yaw and shot.tilt == p.tilt
        and not shot.flat and shot.zoneRevision == data.zoneRevision and shot.blink == p.blink and shot.ppm == p.ppm and shot.w == p.w and shot.h == p.h and gpu.w == sw and gpu.h == sh and shot.sky == data.sky.key and shot.light == data.light and (data.light == 0 or shot.brightness == settings.nightBrightness)) then
        if renderTo(gpu, p) then
            shot.flat=false
            shot.valid = true
            shot.zoned, shot.blink, shot.zoneRevision = p.zoned, p.blink, data.zoneRevision
            shot.sky, shot.light, shot.brightness = data.sky.key, data.light, settings.nightBrightness
            shot.x, shot.y, shot.z, shot.yaw, shot.tilt, shot.ppm, shot.w, shot.h = p.x, p.y, p.z, p.yaw, p.tilt, p.ppm, p.w, p.h
        end
    end
    if not p then radarPresent() end
end

addEventHandler('onD3DPresent', function()
    if data.ready then
        data.stepAt = os.clock()
        local okS, errS = pcall(data.step)
        if not okS and data.stepErr ~= tostring(errS) then data.stepErr = tostring(errS); print('[SA 3D Map] step: ' .. data.stepErr) end
        ffi.typeof('int')   -- FFI снова за основным потоком, а не за сопрограммой маршрута
    end
    local t0 = os.clock()
    local ok, err = pcall(onPresent)
    data.tPresent = (data.tPresent or 0) + os.clock() - t0
    if not ok then gpu.failed = tostring(err); print('[SA 3D Map] ' .. tostring(err)) end
end)
addEventHandler('onD3DDeviceLost', function()
    -- Reset пройдёт, только если на устройстве не осталось ссылок на наши ресурсы
    -- (иначе игра бесконечно пытается восстановить устройство и зависает)
    gpu.lost = true
    if dev ~= nil then
        pcall(function()
            for i = 0, 7 do D.SetTexture(dev, i, nil) end
            D.SetStreamSource(dev, 0, nil, 0, 0)
            D.SetIndices(dev, nil)
        end)
    end
    releaseDefaultPool()
    shot.valid = false
    radar.ready = false
end)

-------------------------------------------------------------------------------
-- Маршрут до метки (граф дорог из путевых узлов игры)
-------------------------------------------------------------------------------
local road = { ok = false, err = nil, n = 0, e = 0 }
-- route = { x = {}, y = {}, z = {}, n, from (первый ещё не пройденный отрезок), wx, wy }
local route = nil
local TURN_PENALTY = 90       -- метров "штрафа" за поворот на перекрёстке
local SHARP_PENALTY = 120     -- дополнительно за крутой поворот / разворот
local ROUTE_COLOR = { 70, 150, 255 }   -- как метка игрока
local ROUTE_DARK = { 20, 50, 110 }
-- настройки (resource\sa3dmap\settings.ini)


local loadRoads, updateRoute
do
loadRoads = function()
    local f = io.open(ROADS_FILE, 'rb')
    if not f then road.err = 'нет roads.bin'; return false end
    local s = f:read('*a'); f:close()
    if not s or #s < 16 then road.err = 'roads.bin повреждён'; return false end
    local hp = ffi.cast('const int32_t*', s)
    if hp[0] ~= 0x52443353 then road.err = 'roads.bin: неверный формат'; return false end
    local n, e = hp[2], hp[3]
    if n <= 0 or e <= 0 or #s ~= 16 + n * 16 + (n + 1) * 4 + e * 4 then road.err = 'roads.bin обрезан'; return false end
    local nf = ffi.cast('const float*', ffi.cast('const char*', s) + 16)
    local off = ffi.cast('const int32_t*', ffi.cast('const char*', s) + 16 + n * 16)
    local tgt = ffi.cast('const int32_t*', ffi.cast('const char*', s) + 16 + n * 16 + (n + 1) * 4)
    if off[0] ~= 0 or off[n] ~= e then road.err = 'roads.bin: диапазон'; return false end
    for j = 0,n-1 do
        if off[j] > off[j+1] then road.err = 'roads.bin: порядок'; return false end
    end
    for j = 0,e-1 do
        if tgt[j] < 0 or tgt[j] >= n then road.err = 'roads.bin: узел'; return false end
    end
    road.n, road.e = n, e
    road.x, road.y, road.z = ffi.new('float[?]', n), ffi.new('float[?]', n), ffi.new('float[?]', n)
    road.off, road.tgt, road.from = ffi.new('int32_t[?]', n + 1), ffi.new('int32_t[?]', e), ffi.new('int32_t[?]', e)
    road.len = ffi.new('float[?]', e)
    road.grid = {}
    for i = 0, n - 1 do
        road.x[i], road.y[i], road.z[i] = nf[i * 4], nf[i * 4 + 1], nf[i * 4 + 2]
    end
    for i = 0, n do road.off[i] = off[i] end
    for i = 0, n - 1 do
        for k = off[i], off[i + 1] - 1 do
            local t = tgt[k]
            road.tgt[k], road.from[k] = t, i
            local dx, dy, dz = road.x[t] - road.x[i], road.y[t] - road.y[i], road.z[t] - road.z[i]
            road.len[k] = math.sqrt(dx * dx + dy * dy + dz * dz)
        end
        if off[i + 1] > off[i] then
            local key = math.floor(road.x[i] / 100) * 1000 + math.floor(road.y[i] / 100)
            local cell = road.grid[key]
            if not cell then cell = {}; road.grid[key] = cell end
            cell[#cell + 1] = i
        end
    end
    -- рабочие массивы поиска
    road.dist = ffi.new('double[?]', e)
    road.prev = ffi.new('int32_t[?]', e)
    road.stamp = ffi.new('int32_t[?]', e)
    road.closed = ffi.new('int32_t[?]', e)
    road.heapCap = e * 4 + 64
    road.hk = ffi.new('double[?]', road.heapCap)
    road.hv = ffi.new('int32_t[?]', road.heapCap)
    road.search = 0
    road.ok = true
    return true
end

local function nearestNode(x, y)
    local gx, gy = math.floor(x / 100), math.floor(y / 100)
    local best, bd = nil, 1e18
    for r = 0, 8 do
        for i = gx - r, gx + r do
            for j = gy - r, gy + r do
                if math.max(math.abs(i - gx), math.abs(j - gy)) == r then
                    local cell = road.grid[i * 1000 + j]
                    if cell then
                        for _, id in ipairs(cell) do
                            local dx, dy = road.x[id] - x, road.y[id] - y
                            local d = dx * dx + dy * dy
                            if d < bd then bd, best = d, id end
                        end
                    end
                end
            end
        end
        if best and math.sqrt(bd) < r * 100 then break end
    end
    return best
end

-- ближайший к точке отрезок дороги. Разница высот штрафуется: под мостом выбирается
-- дорога внизу, а не мост над головой. Возвращает концы отрезка и расстояния до них
local function nearestEdge(x, y, z)
    local gx, gy = math.floor(x / 100), math.floor(y / 100)
    local bd, bu, bv, bt, bl = 1e18, nil, nil, 0, 0
    for r = 0, 8 do
        for i = gx - r, gx + r do
            for j = gy - r, gy + r do
                if math.max(math.abs(i - gx), math.abs(j - gy)) == r then
                    local cell = road.grid[i * 1000 + j]
                    if cell then
                        for _, u in ipairs(cell) do
                            for k = road.off[u], road.off[u + 1] - 1 do
                                local v = road.tgt[k]
                                local ax, ay, az = road.x[u], road.y[u], road.z[u]
                                local dx, dy, dz = road.x[v] - ax, road.y[v] - ay, road.z[v] - az
                                local l2 = dx * dx + dy * dy
                                local t = l2 > 0 and ((x - ax) * dx + (y - ay) * dy) / l2 or 0
                                if t < 0 then t = 0 elseif t > 1 then t = 1 end
                                local ex, ey = ax + dx * t - x, ay + dy * t - y
                                local d = ex * ex + ey * ey
                                if z then
                                    local hz = math.abs(az + dz * t - z)
                                    if hz > 3 then d = d + ((hz - 3) * 6) ^ 2 end
                                end
                                if d < bd then bd, bu, bv, bt, bl = d, u, v, t, math.sqrt(l2) end
                            end
                        end
                    end
                end
            end
        end
        if bu and math.sqrt(bd) < r * 100 then break end
    end
    if not bu then return nil end
    return bu, bv, bt * bl, (1 - bt) * bl
end
-- A* по направленным рёбрам: штраф за повороты на перекрёстках даёт прямой маршрут,
-- а не самый короткий с кучей поворотов
local function findPath(seeds, gNode)
    local R = road
    R.search = R.search + 1
    local id = R.search
    local hk, hv = R.hk, R.hv
    local hn = 0
    local gx, gy = R.x[gNode], R.y[gNode]
    local function push(key, v)
        if hn >= R.heapCap then return end
        local i = hn; hn = hn + 1
        while i > 0 do
            local p = math.floor((i - 1) / 2)
            if hk[p] <= key then break end
            hk[i], hv[i] = hk[p], hv[p]
            i = p
        end
        hk[i], hv[i] = key, v
    end
    local function pop()
        local v = hv[0]
        hn = hn - 1
        local key, val = hk[hn], hv[hn]
        local i = 0
        while true do
            local l = i * 2 + 1
            if l >= hn then break end
            local r = l + 1
            if r < hn and hk[r] < hk[l] then l = r end
            if hk[l] >= key then break end
            hk[i], hv[i] = hk[l], hv[l]
            i = l
        end
        hk[i], hv[i] = key, val
        return v
    end
    local function h(n)
        local dx, dy = R.x[n] - gx, R.y[n] - gy
        return math.sqrt(dx * dx + dy * dy)
    end
    for _, sd in ipairs(seeds) do
        local sNode, c0 = sd[1], sd[2]
        if sNode == gNode then return { sNode } end
        for k = R.off[sNode], R.off[sNode + 1] - 1 do
            if R.stamp[k] ~= id or c0 + R.len[k] < R.dist[k] then
                R.stamp[k] = id; R.dist[k] = c0 + R.len[k]; R.prev[k] = -1; R.closed[k] = 0
                push(R.dist[k] + h(R.tgt[k]), k)
            end
        end
    end
    local found = -1
    local iter = 0
    while hn > 0 do
        iter = iter + 1
        if iter > 400000 then break end
        if road.deadline and iter % 200 == 0 and os.clock() >= road.deadline then coroutine.yield() end   -- продолжим в следующем кадре
        local k = pop()
        if R.closed[k] ~= id then
            R.closed[k] = id
            local v = R.tgt[k]
            if v == gNode then found = k; break end
            local u = R.from[k]
            local deg = R.off[v + 1] - R.off[v]
            local ax, ay = R.x[v] - R.x[u], R.y[v] - R.y[u]
            local al = math.sqrt(ax * ax + ay * ay) + 1e-6
            for k2 = R.off[v], R.off[v + 1] - 1 do
                local w = R.tgt[k2]
                if w ~= u or deg == 1 then
                    local cost = R.dist[k] + R.len[k2]
                    if deg >= 3 then
                        local bx, by = R.x[w] - R.x[v], R.y[w] - R.y[v]
                        local cosA = (ax * bx + ay * by) / (al * (math.sqrt(bx * bx + by * by) + 1e-6))
                        if cosA < 0.82 then cost = cost + TURN_PENALTY end
                        if cosA < -0.3 then cost = cost + SHARP_PENALTY end
                    end
                    if R.stamp[k2] ~= id or cost < R.dist[k2] then
                        if R.stamp[k2] ~= id then R.closed[k2] = 0 end
                        R.stamp[k2] = id; R.dist[k2] = cost; R.prev[k2] = k
                        push(cost + h(w), k2)
                    end
                end
            end
        end
    end
    if found < 0 then return nil end
    local nodes = {}
    local k = found
    nodes[1] = R.tgt[k]
    while k >= 0 do
        table.insert(nodes, 1, R.from[k])
        k = R.prev[k]
    end
    return nodes
end

-- маршрут: r.nx/ny/nz - точки пути по дорогам (последняя - метка);
-- r.x/y/z (1..r.n) - то, что рисуется: игрок + оставшаяся впереди часть пути
local function hasEdge(a, b)
    for k = road.off[a], road.off[a + 1] - 1 do if road.tgt[k] == b then return true end end
    return false
end

local ROADSIDE = 8   -- метка ближе этого к оси дороги считается стоящей на дороге
local function buildRoute(px, py, pz, wx, wy)
    if not road.ok then return nil end
    local u, v, du, dv = nearestEdge(px, py, pz)
    local gu, gv, ga, gb = nearestEdge(wx, wy)
    if not u or not gu then return nil end
    local r = { nx = {}, ny = {}, nz = {}, m = 0, x = {}, y = {}, z = {}, n = 0, from = 1, wx = wx, wy = wy }
    local function add(x, y, z) r.m = r.m + 1; r.nx[r.m], r.ny[r.m], r.nz[r.m] = x, y, z end
    -- точка на отрезке a-b дороги: da, db - расстояния до его концов
    local function along(a, b, da, db)
        local t = (da + db) > 0 and da / (da + db) or 0
        return road.x[a] + (road.x[b] - road.x[a]) * t, road.y[a] + (road.y[b] - road.y[a]) * t, road.z[a] + (road.z[b] - road.z[a]) * t
    end
    -- путь кончается на дороге напротив метки (qx, qy), а не в ближайшем узле:
    -- узел бывает за меткой, и линия проезжала её и возвращалась назад
    local qx, qy, qz = along(gu, gv, ga, gb)
    local same = (u == gu and v == gv) or (u == gv and v == gu)
    local pa = (u == gu) and du or dv            -- игрок: расстояние от gu
    if same and (ga >= pa or hasEdge(gv, gu)) then
        add(along(u, v, du, dv))                 -- игрок и метка на одном отрезке - прямо
    else
        local seeds = same and { { gv, gb } } or { { u, du }, { v, dv } }
        local goal, other = gu, gv
        local nodes = findPath(seeds, goal)
        if not nodes then goal, other = gv, gu; nodes = findPath(seeds, goal) end
        if not nodes then return nil end
        local cnt = #nodes
        if cnt > 1 and nodes[cnt - 1] == other then cnt = cnt - 1 end   -- точка q уже проехана
        for i = 1, cnt do add(road.x[nodes[i]], road.y[nodes[i]], road.z[nodes[i]]) end
    end
    local off = math.sqrt((wx - qx) ^ 2 + (wy - qy) ^ 2)
    if off < ROADSIDE then
        -- метка на дороге: плавно к ней, без бокового крючка у самой метки
        while r.m > 1 do
            local ax, ay, bx, by = r.nx[r.m - 1], r.ny[r.m - 1], r.nx[r.m], r.ny[r.m]
            local ex, ey, cx, cy = wx - bx, wy - by, wx - ax, wy - ay
            local d2, l = ex * ex + ey * ey, math.sqrt(cx * cx + cy * cy)
            local back = (bx - ax) * ex + (by - ay) * ey < 0
            local chord = l > 0 and math.abs(cx * (by - ay) - cy * (bx - ax)) / l or 0
            local near = math.max(4, 2 * off)
            if d2 > near * near or not (back or chord < off + 1) then break end
            r.m = r.m - 1
        end
        for i = r.m + 1, #r.nx do r.nx[i], r.ny[i], r.nz[i] = nil, nil, nil end
    else
        add(qx, qy, qz)                          -- метка в стороне: по дороге до неё, затем поворот
    end
    add(wx, wy, groundZ(wx, wy))
    return r
end
-- расстояние от игрока до пути и индекс первой точки пути впереди него
local function routeProgress(r, x, y, z)
    local bd, bi, bt = 1e18, 1, 0
    for i = 1, r.m - 1 do
        local ax, ay, bx, by = r.nx[i], r.ny[i], r.nx[i + 1], r.ny[i + 1]
        local dx, dy = bx - ax, by - ay
        local l2 = dx * dx + dy * dy
        local t = l2 > 0 and ((x - ax) * dx + (y - ay) * dy) / l2 or 0
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
        local ex, ey = ax + dx * t - x, ay + dy * t - y
        local d = ex * ex + ey * ey
        if z and i < r.m - 1 then
            local hz = math.abs(r.nz[i] + (r.nz[i + 1] - r.nz[i]) * t - z)
            if hz > 4 then d = d + ((hz - 4) * 6) ^ 2 end   -- под мостом / на мосту - это не тот путь
        end
        if d < bd then bd, bi, bt = d, i, t end
    end
    if r.m == 1 then
        local dx, dy = r.nx[1] - x, r.ny[1] - y
        return math.sqrt(dx * dx + dy * dy), 1
    end
    -- проекция на начало отрезка - эта точка ещё впереди
    return math.sqrt(bd), (bt <= 0.001) and bi or bi + 1
end

local function refreshShown(r, s, px, py, pz)
    r.n = 1; r.x[1], r.y[1], r.z[1] = px, py, pz
    for i = s, r.m do
        r.n = r.n + 1; r.x[r.n], r.y[r.n], r.z[r.n] = r.nx[i], r.ny[i], r.nz[i]
    end
    for i = r.n + 1, #r.x do r.x[i], r.y[i], r.z[i] = nil, nil, nil end
    r.from = 1
end

-- вызывается из main() несколько раз в секунду
updateRoute = function(wx, wy, px, py, pz)
    if not wx or not px or not road.ok then route = nil; road.job = nil; return end
    local r, now = route, os.clock()
    local function moved(o) return math.abs(o.wx - wx) > 0.05 or math.abs(o.wy - wy) > 0.05 end
    if r and moved(r) then r = nil; route = nil end
    if road.job and moved(road.job) then road.job = nil end
    local d, s
    if r then d, s = routeProgress(r, px, py, pz) end
    -- поиск пути идёт частями в routeStep; после съезда с маршрута - не чаще раза в 2 с
    if not road.job and (not r or d > 35) then
        local last = road.last
        if not last or moved(last) or now - last.t > 2 then
            road.job = { wx = wx, wy = wy, px = px, py = py, pz = pz, co = coroutine.create(buildRoute) }
        end
    end
    if r then refreshShown(r, s, px, py, pz) end
end

-- каждый кадр: продолжить поиск пути, не дольше 2 мс (целиком он занимал до 120 мс в одном кадре)
data.routeStep = function()
    local j = road.job
    if not j then return end
    road.deadline = os.clock() + 0.002
    road.keep = j.co   -- не даём сборщику удалить её, пока FFI может считать её текущей
    local ok, r = coroutine.resume(j.co, j.px, j.py, j.pz, j.wx, j.wy)
    data.ffiHome()
    road.deadline = nil
    if ok and coroutine.status(j.co) ~= 'dead' then return end
    road.job, road.last = nil, { wx = j.wx, wy = j.wy, t = os.clock() }
    if not ok then road.err = tostring(r); print('[SA 3D Map] route: ' .. road.err); r = nil end
    route = r
    if r then
        local _, s = routeProgress(r, j.px, j.py, j.pz)
        refreshShown(r, s, j.px, j.py, j.pz)
    end
end
end

-------------------------------------------------------------------------------
-- Рисование на радаре (вызывается игрой вместо CRadar::DrawRadarMap)
-------------------------------------------------------------------------------
local radarCallback, blipsCallback, hudCallback, mapCallCallback
pcall(ffi.cdef, 'uint32_t __stdcall S3D_GetTickCount(void) __asm__("GetTickCount");')
-- игра зовёт наши перехваты, когда Lua не работает, и LuaJIT входит в них на том потоке, который последним
-- вызывал C. После своих временных сопрограмм делаем вызов отсюда, чтобы это не была завершённая сопрограмма
function data.ffiHome() ffi.C.S3D_GetTickCount() end
do
local function setTLV(v, x, y, u, w)
    v.x, v.y, v.z, v.rhw, v.color, v.u, v.v = x - 0.5, y - 0.5, 0, 1, 0xFFFFFFFF, u, w
end

local function argb(r, g, b, a)
    local v = bit.bor(bit.lshift(a or 255, 24), bit.lshift(r, 16), bit.lshift(g, 8), b)
    if v < 0 then v = v + 4294967296 end
    return v
end

-- одноцветные треугольники: цвет задаётся TEXTUREFACTOR, а не цветом вершин
-- (цвет вершин в состоянии, которое оставляет игра, приходил чёрным)
local function drawSolid(verts, nv, color)
    if nv < 3 then return end
    -- сначала заведомо другое значение: обёртки Direct3D (оверлеи, ReShade и т.п.) могут пропускать
    -- "повторную" установку, и белый (значение по умолчанию) тогда не ставится
    D.SetRenderState(dev, 60, 0x01020304)
    D.SetRenderState(dev, 60, color)                 -- TEXTUREFACTOR
    D.DrawPrimitiveUP(dev, 4, math.floor(nv / 3), verts, 28)
end

-- экранная точка радара для точки в координатах радара
local function radarPt(rx, ry)
    v2in.x, v2in.y = rx, ry
    radarToScreen(v2out, v2in)
    return v2out.x, v2out.y
end

-- размер радара на экране (пикселей на единицу радиуса по x)
local function radarScale()
    local x0 = radarPt(0, 0)
    local x1 = radarPt(1, 0)
    return math.abs(x1 - x0)
end

-- линия маршрута толщиной th пикселей в verts; отрезки обрезаются кругом радара
local function buildRouteVerts(r, c, s, range, ox, oy, th)
    local nv = 0
    local lim = 0.96
    for i = r.from, r.n - 1 do
        local ax, ay = worldToRadar(r.x[i], r.y[i], c, s, range, ox, oy)
        local bx, by = worldToRadar(r.x[i + 1], r.y[i + 1], c, s, range, ox, oy)
        local dx, dy = bx - ax, by - ay
        local A = dx * dx + dy * dy
        if A > 1e-9 then
            local B = 2 * (ax * dx + ay * dy)
            local C = ax * ax + ay * ay - lim * lim
            local disc = B * B - 4 * A * C
            if disc > 0 then
                local sq = math.sqrt(disc)
                local t0, t1 = (-B - sq) / (2 * A), (-B + sq) / (2 * A)
                if t0 < 0 then t0 = 0 end
                if t1 > 1 then t1 = 1 end
                if t1 > t0 and nv + 6 <= ROUTE_MAX_V then
                    local sx0, sy0 = radarPt(ax + dx * t0, ay + dy * t0)
                    local sx1, sy1 = radarPt(ax + dx * t1, ay + dy * t1)
                    local ex, ey = sx1 - sx0, sy1 - sy0
                    local el = math.sqrt(ex * ex + ey * ey)
                    if el > 0.01 then
                        -- чуть длиннее, чтобы стыки отрезков не рвались
                        local ux, uy = ex / el * th * 0.5, ey / el * th * 0.5
                        local nx, ny = -uy, ux
                        sx0, sy0, sx1, sy1 = sx0 - ux, sy0 - uy, sx1 + ux, sy1 + uy
                        setTLV(routeVerts[nv], sx0 + nx, sy0 + ny, 0, 0)
                        setTLV(routeVerts[nv + 1], sx1 + nx, sy1 + ny, 0, 0)
                        setTLV(routeVerts[nv + 2], sx1 - nx, sy1 - ny, 0, 0)
                        setTLV(routeVerts[nv + 3], sx0 + nx, sy0 + ny, 0, 0)
                        setTLV(routeVerts[nv + 4], sx1 - nx, sy1 - ny, 0, 0)
                        setTLV(routeVerts[nv + 5], sx0 - nx, sy0 - ny, 0, 0)
                        nv = nv + 6
                    end
                end
            end
        end
    end
    return nv
end

local function drawRadarRoute(c, s, range, ox, oy)
    local r = route
    if not r or r.n < 2 then return end
    local th = math.max(2, radarScale() * 0.05)
    local nv = buildRouteVerts(r, c, s, range, ox, oy, th + 2)
    drawSolid(routeVerts, nv, argb(ROUTE_DARK[1], ROUTE_DARK[2], ROUTE_DARK[3], 255))
    nv = buildRouteVerts(r, c, s, range, ox, oy, th)
    drawSolid(routeVerts, nv, argb(ROUTE_COLOR[1], ROUTE_COLOR[2], ROUTE_COLOR[3], 255))
end

-- выпуклый многоугольник (координаты радара) обрезается кругом радара (многоугольник из ZCLIP_N сторон)
local ZCLIP_N = 40
local clipAx, clipAy = {}, {}
for i = 0, ZCLIP_N - 1 do
    local a = i / ZCLIP_N * 2 * math.pi
    clipAx[i], clipAy[i] = math.cos(a) * 0.985, math.sin(a) * 0.985
end
local function clipToCircle(px, py, n)
    for e = 0, ZCLIP_N - 1 do
        if n < 3 then return n end
        local ax, ay = clipAx[e], clipAy[e]
        local bx, by = clipAx[(e + 1) % ZCLIP_N], clipAy[(e + 1) % ZCLIP_N]
        local ox, oy, m = {}, {}, 0
        for i = 1, n do
            local j = i % n + 1
            local di = (bx - ax) * (py[i] - ay) - (by - ay) * (px[i] - ax)
            local dj = (bx - ax) * (py[j] - ay) - (by - ay) * (px[j] - ax)
            if di >= 0 then m = m + 1; ox[m], oy[m] = px[i], py[i] end
            if (di >= 0) ~= (dj >= 0) then
                local t = di / (di - dj)
                m = m + 1; ox[m], oy[m] = px[i] + (px[j] - px[i]) * t, py[i] + (py[j] - py[i]) * t
            end
        end
        px, py, n = ox, oy, m
    end
    return n, px, py
end

-- зоны банд/капты на радаре (SA-MP рисует их внутри DrawRadarMap, который мы заменили)
local function drawRadarZones(c, s, range, ox, oy)
    if next(zones) == nil then return end
    local blink = (os.clock() % 1.0) < 0.5
    D.SetRenderState(dev, 27, 1)   -- ALPHABLENDENABLE
    D.SetRenderState(dev, 19, 5)   -- SRCBLEND SRCALPHA
    D.SetRenderState(dev, 20, 6)   -- DESTBLEND INVSRCALPHA
    for _, z in data.orderedZones() do
        local col = (z.flash and blink) and z.flash or z
        if col.a > 0 then
            local px, py = {}, {}
            px[1], py[1] = worldToRadar(z.x0, z.y0, c, s, range, ox, oy)
            px[2], py[2] = worldToRadar(z.x1, z.y0, c, s, range, ox, oy)
            px[3], py[3] = worldToRadar(z.x1, z.y1, c, s, range, ox, oy)
            px[4], py[4] = worldToRadar(z.x0, z.y1, c, s, range, ox, oy)
            -- вращение может поменять обход - обходим против часовой
            local area = 0
            for i = 1, 4 do local j = i % 4 + 1; area = area + px[i] * py[j] - px[j] * py[i] end
            if area < 0 then px[2], px[4], py[2], py[4] = px[4], px[2], py[4], py[2] end
            local minx, maxx, miny, maxy = 1e9, -1e9, 1e9, -1e9
            for i = 1, 4 do
                minx, maxx = math.min(minx, px[i]), math.max(maxx, px[i])
                miny, maxy = math.min(miny, py[i]), math.max(maxy, py[i])
            end
            if maxx > -1 and minx < 1 and maxy > -1 and miny < 1 then
                local n, qx, qy = clipToCircle(px, py, 4)
                if n >= 3 then
                    local nv = 0
                    local sx, sy = {}, {}
                    for i = 1, n do sx[i], sy[i] = radarPt(qx[i], qy[i]) end
                    for i = 2, n - 1 do
                        if nv + 3 > ROUTE_MAX_V then break end
                        setTLV(routeVerts[nv], sx[1], sy[1], 0, 0)
                        setTLV(routeVerts[nv + 1], sx[i], sy[i], 0, 0)
                        setTLV(routeVerts[nv + 2], sx[i + 1], sy[i + 1], 0, 0)
                        nv = nv + 3
                    end
                    drawSolid(routeVerts, nv, argb(col.r, col.g, col.b, math.min(100,col.a)))
                end
            end
        end
    end
    D.SetRenderState(dev, 27, 0)
end

-- круг (веер треугольников) в пикселях экрана
local function addDisc(nv, cx, cy, rad, seg)
    for i = 0, seg - 1 do
        local a0, a1 = i / seg * 2 * math.pi, (i + 1) / seg * 2 * math.pi
        setTLV(routeVerts[nv], cx, cy, 0, 0)
        setTLV(routeVerts[nv + 1], cx + math.cos(a0) * rad, cy + math.sin(a0) * rad, 0, 0)
        setTLV(routeVerts[nv + 2], cx + math.cos(a1) * rad, cy + math.sin(a1) * rad, 0, 0)
        nv = nv + 3
    end
    return nv
end

-- метка игрока на радаре в стиле нашей карты (иконку игры прячем)
local function drawRadarPin(c, s, range, ox, oy)
    if not getTargetBlipCoordinates then return end
    local ok, res, wx, wy = pcall(getTargetBlipCoordinates)
    if not ok or not res then return end
    local rx, ry = worldToRadar(wx, wy, c, s, range, ox, oy)
    local d = math.sqrt(rx * rx + ry * ry)
    if d > 0.92 then rx, ry = rx / d * 0.92, ry / d * 0.92 end   -- за краем радара - прижимается к краю
    local sx, sy = radarPt(rx, ry)
    local k = radarScale() / 147   -- 147 px - полуширина радара при 1080p
    local R = math.max(6, 10 * k)
    -- круг точно на месте метки (закрывает иконку игры), остриё под ним
    local cy = sy
    sy = cy + R * 1.9
    local nv = 0
    setTLV(routeVerts[0], sx, sy, 0, 0)
    setTLV(routeVerts[1], sx - R * 0.75, cy + R * 0.55, 0, 0)
    setTLV(routeVerts[2], sx + R * 0.75, cy + R * 0.55, 0, 0)
    nv = addDisc(3, sx, cy, R + 1.5, 16)
    drawSolid(routeVerts, nv, argb(255, 255, 255, 255))
    nv = addDisc(0, sx, cy, R, 16)
    setTLV(routeVerts[nv], sx, sy - 1.5, 0, 0)
    setTLV(routeVerts[nv + 1], sx - R * 0.62, cy + R * 0.5, 0, 0)
    setTLV(routeVerts[nv + 2], sx + R * 0.62, cy + R * 0.5, 0, 0)
    nv = nv + 3
    drawSolid(routeVerts, nv, argb(235, 70, 80, 255))
    nv = addDisc(0, sx, cy, R * 0.4, 12)
    drawSolid(routeVerts, nv, argb(255, 255, 255, 255))
end

-- прямоугольный или увеличенный радар целиком рисует ImGui, круглый радар игры под ним прячется
function data.radarOverlay()
    -- с ModernCore карту рисуем всегда поверх кадра: рисунок внутри радара игры он в повторах кадров теряет (мигание)
    return radar.blipsHooked and not radar.noMask and (settings.wide or settings.radarSize ~= 1 or data.mcRadar)
        and radar.shot.wide == settings.wide
end
local maskOld = ffi.new('unsigned long[1]')
-- запрет записи цвета: игра "рисует" диск радара, стрелку и север, но на экране их нет
function data.radarMask(on)
    if on then
        maskOld[0] = 15
        if D.GetRenderState(dev, 168, maskOld) < 0 or maskOld[0] == 0 then maskOld[0] = 15 end
        D.SetRenderState(dev, 168, 0)
        radar.masked = true
    elseif radar.masked then
        radar.masked = false
        D.SetRenderState(dev, 168, maskOld[0])
    end
end

-- true: наша карта нарисована; false: пусть рисует игра
local function drawRadarOurs(fromBlips)
    if not (radar.ready and gpu.uploaded and not gpu.failed and not radar.failed and dev ~= nil and radarT.rtTex ~= nil) then return false end
    if gpu.lost or D.TestCooperativeLevel(dev) ~= 0 then gpu.lost = true; return false end
    local okI, interior = pcall(getActiveInterior)
    if okI and interior and interior ~= 0 then return false end
    local c, s, range, ox, oy = radarState()
    if not (range > 1 and range < 100000) or math.abs(c * c + s * s - 1) > 0.05 then return false end
    local sh = radar.shot
    -- картинка отстаёт на кадр; после телепорта она чужая - пусть рисует игра
    if math.abs(ox - sh.x) > sh.range * 0.25 or math.abs(oy - sh.y) > sh.range * 0.25 or math.abs(range - sh.range) > sh.range * 0.3 then return false end
    if radarT.sb == nil then
        if D.CreateStateBlock(dev, 1, ppv) < 0 then return false end
        radarT.sb = ppv[0]
    end
    if data.radarOverlay() then
        radar.mapDrawn, radar.overlay = true, true
        return true
    end
    if not fromBlips then drawRadarMask() end
    -- из перехвата значков рамка радара уже нарисована: круг чуть меньше, чтобы её не закрыть
    local R = fromBlips and 0.95 or 1
    vfn(radarT.sb, 4, SIG.SB_Capture)(radarT.sb)
    local ok, err = pcall(function()
        -- круг радара: точки экрана по текущему состоянию радара, текстурные координаты -
        -- по состоянию, с которым нарисована картинка (компенсация отставания на кадр)
        for i = 0, RADAR_SEG + 1 do
            local rx, ry
            if i == 0 then rx, ry = 0, 0
            else
                local a = (i - 1) / RADAR_SEG * 2 * math.pi
                rx, ry = math.cos(a) * R, math.sin(a) * R
            end
            local sx, sy = radarPt(rx, ry)
            local xu, yu = c * rx - s * ry, s * rx + c * ry
            local wx, wy = ox + range * xu, oy + range * yu
            local qx, qy = worldToRadar(wx, wy, sh.c, sh.s, sh.range, sh.x, sh.y)
            setTLV(radarFan[i], sx, sy, (qx + 1) * 0.5, (1 - qy) * 0.5)
        end
        local rs, tss, ss = D.SetRenderState, D.SetTextureStageState, D.SetSamplerState
        rs(dev, 7, 0)      -- ZENABLE
        rs(dev, 14, 0)     -- ZWRITEENABLE
        rs(dev, 27, 0)     -- ALPHABLENDENABLE
        rs(dev, 15, 0)     -- ALPHATESTENABLE
        rs(dev, 22, 1)     -- CULLMODE NONE
        rs(dev, 28, 0)     -- FOGENABLE
        rs(dev, 137, 0)    -- LIGHTING
        rs(dev, 52, 0)     -- STENCILENABLE
        rs(dev, 174, 0)    -- SCISSORTESTENABLE
        rs(dev, 168, 15)   -- COLORWRITEENABLE
        rs(dev, 8, 3)      -- FILLMODE SOLID
        rs(dev, 9, 2)      -- SHADEMODE GOURAUD
        rs(dev, 29, 0)     -- SPECULARENABLE
        tss(dev, 0, 1, 2)  -- COLOROP SELECTARG1
        tss(dev, 0, 2, 2)  -- COLORARG1 TEXTURE
        tss(dev, 0, 4, 2)  -- ALPHAOP SELECTARG1
        tss(dev, 0, 5, 2)  -- ALPHAARG1 TEXTURE
        tss(dev, 0, 11, 0) -- TEXCOORDINDEX 0
        tss(dev, 0, 24, 0) -- TEXTURETRANSFORMFLAGS DISABLE
        tss(dev, 1, 1, 1)  -- stage1 COLOROP DISABLE
        tss(dev, 1, 4, 1)  -- stage1 ALPHAOP DISABLE
        ss(dev, 0, 1, 3)   -- ADDRESSU CLAMP
        ss(dev, 0, 2, 3)   -- ADDRESSV CLAMP
        ss(dev, 0, 5, 2)   -- MAGFILTER LINEAR
        ss(dev, 0, 6, 2)   -- MINFILTER LINEAR
        ss(dev, 0, 7, 0)   -- MIPFILTER NONE
        D.SetVertexShader(dev, nil)
        D.SetPixelShader(dev, nil)
        D.SetFVF(dev, 0x144)   -- XYZRHW | DIFFUSE | TEX1
        D.SetTexture(dev, 0, radarT.rtTex)
        D.DrawPrimitiveUP(dev, 6, RADAR_SEG, radarFan, 28)   -- TRIANGLEFAN
        -- дальше всё одноцветное: цвет = TEXTUREFACTOR
        D.SetTexture(dev, 0, nil)
        tss(dev, 0, 2, 3)  -- COLORARG1 TFACTOR
        tss(dev, 0, 5, 3)  -- ALPHAARG1 TFACTOR
        if not sh.zoned then drawRadarZones(c, s, range, ox, oy) end
        drawRadarRoute(c, s, range, ox, oy)
    end)
    vfn(radarT.sb, 5, SIG.SB_Apply)(radarT.sb)
    if not ok then radar.failed = tostring(err); return false end
    radar.mapDrawn = true
    return true
end

-- масштаб радара: игра каждый кадр заново считает дальность (180 м пешком, до 350 в машине)
-- и сразу после этого зовёт нас; мы делим её на settings.radarZoom - и карта, и иконки игры
-- рисуются в одном масштабе
local function applyRadarZoom()
    local p = ffi.cast(F32P, R_RANGE)
    local range = p[0]
    if radar.lastSetRange and range == radar.lastSetRange then return end   -- игра не пересчитала - не делим повторно
    local z = settings.radarZoom or 1
    -- рамка больше или меньше, а масштаб местности прежний: меняется охват
    if data.radarOverlay() then z = z / settings.radarSize end
    if z ~= 1 and range > 1 and range < 100000 then
        p[0] = range / z
        radar.lastSetRange = p[0]
    else
        radar.lastSetRange = nil
    end
end

-- значки сервера на радаре (вместо иконок игры): экранные позиции; рисует ImGui в onD3DPresent
local FRAME_COUNTER = ffi.cast('uint32_t*', 0xB7CB4C)   -- CTimer::m_FrameCounter
local function collectRadarIcons(list, c, s, range, ox, oy)
    local k = radarScale() / 147   -- 147 px - полуширина радара при 1080p
    local cx,cy=radarPt(0,0)
    local _,top=radarPt(0,1)
    local places, players = {}, {}
    if radar.overlay then
        radarIcons.frame={items=list,places=places,players=players,k=k,n=FRAME_COUNTER[0],t=os.clock(),cx=cx,cy=cy,rx=k*147,ry=math.abs(cy-top)}
        return
    end
    for _, it in ipairs(list) do
        local rx, ry = worldToRadar(it.x, it.y, c, s, range, ox, oy)
        local d = math.sqrt(rx * rx + ry * ry)
        local show = true
        if d > 0.94 then
            if it.short then show = false else rx, ry = rx / d * 0.94, ry / d * 0.94 end
        end
        if show then
            it.sx, it.sy = radarPt(rx, ry)
            if it.glyph == 'player' then players[#players + 1] = it else places[#places + 1] = it end
        end
    end
    radarIcons.frame = { places = places, players = players, k = k, n = FRAME_COUNTER[0], t = os.clock(), cx=cx, cy=cy, ry=math.abs(cy-top) }
end
-- рисование поверх радара в своём состоянии устройства
local function withRadarState(fn)
    if radarT.sb == nil then return end
    vfn(radarT.sb, 4, SIG.SB_Capture)(radarT.sb)
    local ok, err = pcall(function()
        local rs, tss = D.SetRenderState, D.SetTextureStageState
        rs(dev, 7, 0); rs(dev, 14, 0); rs(dev, 15, 0); rs(dev, 22, 1); rs(dev, 28, 0)
        rs(dev, 137, 0); rs(dev, 52, 0); rs(dev, 174, 0); rs(dev, 168, 15); rs(dev, 8, 3)
        rs(dev, 27, 1); rs(dev, 19, 5); rs(dev, 20, 6)   -- прозрачность (обводка игроков)
        tss(dev, 0, 1, 2); tss(dev, 0, 2, 3); tss(dev, 0, 4, 2); tss(dev, 0, 5, 3)
        tss(dev, 1, 1, 1); tss(dev, 1, 4, 1)
        D.SetVertexShader(dev, nil); D.SetPixelShader(dev, nil)
        D.SetFVF(dev, 0x144); D.SetTexture(dev, 0, nil)
        fn()
    end)
    vfn(radarT.sb, 5, SIG.SB_Apply)(radarT.sb)
    if not ok then radar.failed = tostring(err) end
end

-- CRadar::DrawBlips (иконки, стрелка игрока, север). Когда радар рисуем мы: наши значки,
-- затем игра без своих иконок (стрелка и север поверх), затем наша метка цели
local drawBlipsOrig = ffi.cast('void(__cdecl*)(void)', 0x588050)
-- карта не нарисована перехватом в конце CRadar::DrawMap (на Аризоне core.asi подменяет DrawMap целиком): рисуем сами
function radar.drawLate(where)
    radar.mapFrame = FRAME_COUNTER[0]
    if radar.viaBlips ~= where then radar.viaBlips = where; print('[SA 3D Map] radar: map hook is not called, drawing the map after ' .. where) end
    radar.mapDrawn, radar.overlay = false, false
    radar.lastCall = os.clock()
    pcall(applyRadarZoom)
    local okD, drawn = pcall(drawRadarOurs, true)
    radar.overlayOk = okD and drawn and radar.overlay or false
    if radar.overlayOk then data.radarMask(true) end
end
-- вызов CRadar::DrawMap из CHud::DrawRadar: сначала DrawMap (с перехватами Аризоны), затем, если надо, наша карта.
-- Так она рисуется там же, где карта игры, и ModernCore, повторяя кадры, повторяет и её
local drawMapFn = ffi.cast('void(__cdecl*)(void)', 0x586B00)
mapCallCallback = function()
    drawMapFn()
    if radar.mapFrame ~= FRAME_COUNTER[0] then radar.drawLate('DrawMap') end
end
blipsCallback = function()
    -- на Аризоне core.asi может подменить CRadar::DrawMap целиком, и перехват карты не вызывается.
    -- Тогда карту рисуем отсюда: CHud::DrawRadar зовёт значки после рамки радара
    if radar.mapFrame ~= FRAME_COUNTER[0] then radar.drawLate('icons') end
    local ours = radar.mapDrawn and radarIcons.hide ~= nil and radarT.sb ~= nil and not radar.failed and not gpu.lost
    radar.mapDrawn = false
    local c, s, range, ox, oy
    if ours then
        c, s, range, ox, oy = radarState()
        ours = range > 1 and range < 100000
    end
    local hid = false
    if ours then
        -- список - до того, как иконки игры помечены "не показывать"
        local okL, list = pcall(radarIcons.list)
        hid = pcall(radarIcons.hide)
        if okL and list then pcall(collectRadarIcons, list, c, s, range, ox, oy) end
    end
    -- то, что стояло в переходе до нас: сама игра или перехват другого мода (ModernCore)
    ;(radar.blipsNext or drawBlipsOrig)()
    data.radarMask(false)
    if ours then
        pcall(radarIcons.restore)
        if not radar.overlay then withRadarState(function() drawRadarPin(c, s, range, ox, oy) end) end
    end
end
-- начало CHud::DrawRadar: в квадратном режиме прячем всё, что рисуют игра и сервер (их карту и рамку).
-- Снимается в blipsCallback после значков
hudCallback = function()
    if radar.overlayOk and data.radarOverlay() then data.radarMask(true) end
end
radarCallback = function()
    radar.mapFrame = FRAME_COUNTER[0]
    radar.mapDrawn, radar.overlay = false, false
    radar.lastCall = os.clock()
    pcall(applyRadarZoom)
    local ok, drawn = pcall(drawRadarOurs)
    radar.overlayOk = ok and drawn and radar.overlay or false
    if not (ok and drawn) then drawRadarMapOrig()
    elseif radar.overlay then data.radarMask(true) end
end
-- код, который вызывает игра, не компилируем: выход из скомпилированного участка внутри перехвата валил lua51.dll
for _, f in ipairs({ radarCallback, blipsCallback, hudCallback, mapCallCallback, radar.drawLate, drawRadarOurs, collectRadarIcons, withRadarState, drawRadarPin,
    applyRadarZoom, drawRadarZones, drawRadarRoute, radarPt, radarScale, radarState, worldToRadar, data.radarMask, data.radarOverlay }) do
    pcall(jit.off, f, true)
end
end -- радар

local function installRadarHook()
    if radar.hooked then return end
    local opcode = memory.getuint8(RADAR_JMP_AT, true)
    local rel = memory.getint32(RADAR_JMP_AT + 1, true)
    if opcode ~= 0xE9 or rel ~= RADAR_MAP_FN - (RADAR_JMP_AT + 5) then
        radar.status = string.format('занято другим модом (%02X %08X)', opcode, bit.band(rel, 0xFFFFFFFF))
        return
    end
    for _, k in ipairs({ 'list', 'hide', 'restore' }) do if radarIcons[k] then pcall(jit.off, radarIcons[k], true) end end
    if data.mcRadar == nil then data.mcRadar = data.noFlatShading() or false; if data.mcRadar then print('[SA 3D Map] radar: ModernCore found, map is drawn over the frame') end end
    radar.cb = radar.cb or ffi.cast('void(__cdecl*)(void)', radarCallback)
    local addr = tonumber(ffi.cast('uintptr_t', radar.cb))
    radar.origRel = rel
    memory.setint32(RADAR_JMP_AT + 1, addr - (RADAR_JMP_AT + 5), true)
    radar.hooked = true
    -- CHud::DrawRadar заканчивается "jmp CRadar::DrawBlips" (0x58AA2D -> 0x588050)
    local BLIPS_JMP_AT, BLIPS_FN = 0x58AA2D, 0x588050
    -- переход может быть уже занят другим модом (ModernCore): встаём перед ним и потом зовём его
    local blipsRel = memory.getint32(BLIPS_JMP_AT + 1, true)
    local blipsTo = (BLIPS_JMP_AT + 5 + blipsRel) % 0x100000000
    if memory.getuint8(BLIPS_JMP_AT, true) == 0xE9 then
        radar.blipsNext = blipsTo ~= BLIPS_FN and ffi.cast('void(__cdecl*)(void)', blipsTo) or nil
        if radar.blipsNext then print(string.format('[SA 3D Map] radar: icons hook chained before %08X', blipsTo)) end
        radar.blipsCb = radar.blipsCb or ffi.cast('void(__cdecl*)(void)', blipsCallback)
        radar.blipsOrigRel = blipsRel
        memory.setint32(BLIPS_JMP_AT + 1, tonumber(ffi.cast('uintptr_t', radar.blipsCb)) - (BLIPS_JMP_AT + 5), true)
        radar.blipsHooked = true
    end
    -- начало CHud::DrawRadar (mov eax, [0x96A7CC]) -> заглушка: call hudCallback; mov eax, [0x96A7CC]; jmp 0x58A335
    local HUD_FN = 0x58A330
    if radar.blipsHooked and memory.getuint32(HUD_FN, true) == 0x96A7CCA1 and memory.getuint8(HUD_FN + 4, true) == 0 then
        pcall(ffi.cdef, 'void* __stdcall S3D_VirtualAlloc(void*, size_t, uint32_t, uint32_t) __asm__("VirtualAlloc");')
        radar.hudCb = radar.hudCb or ffi.cast('void(__cdecl*)(void)', hudCallback)
        radar.hudStub = radar.hudStub or ffi.cast('uint8_t*', ffi.C.S3D_VirtualAlloc(nil, 32, 0x3000, 0x40))
        local m = radar.hudStub
        local a = tonumber(ffi.cast('uintptr_t', m))
        m[0] = 0xE8; ffi.cast('int32_t*', m + 1)[0] = tonumber(ffi.cast('uintptr_t', radar.hudCb)) - (a + 5)
        m[5] = 0xA1; ffi.cast('uint32_t*', m + 6)[0] = 0x96A7CC
        m[10] = 0xE9; ffi.cast('int32_t*', m + 11)[0] = (HUD_FN + 5) - (a + 15)
        memory.setint32(HUD_FN + 1, a - (HUD_FN + 5), true)
        memory.setuint8(HUD_FN, 0xE9, true)
        radar.hudHooked = true
    end
    -- call CRadar::DrawMap внутри CHud::DrawRadar
    local CALL_AT = 0x58A38A
    if memory.getuint8(CALL_AT, true) == 0xE8 and memory.getint32(CALL_AT + 1, true) == 0x586B00 - (CALL_AT + 5) then
        radar.mapCallCb = radar.mapCallCb or ffi.cast('void(__cdecl*)(void)', mapCallCallback)
        memory.setint32(CALL_AT + 1, tonumber(ffi.cast('uintptr_t', radar.mapCallCb)) - (CALL_AT + 5), true)
        radar.mapCallHooked = true
    end
    radar.status = 'on'
end

local function removeRadarHook()
    if not radar.hooked then return end
    memory.setint32(RADAR_JMP_AT + 1, radar.origRel, true)
    radar.hooked = false
    if radar.blipsHooked then
        memory.setint32(0x58AA2D + 1, radar.blipsOrigRel, true)
        radar.blipsHooked = false
    end
    if radar.mapCallHooked then
        memory.setint32(0x58A38A + 1, 0x586B00 - (0x58A38A + 5), true)
        radar.mapCallHooked = false
    end
    if radar.hudHooked then
        memory.setuint8(0x58A330, 0xA1, true)
        memory.setuint32(0x58A331, 0x0096A7CC, true)
        radar.hudHooked = false
    end
end

-------------------------------------------------------------------------------
-- Настройки
-------------------------------------------------------------------------------
local SETTINGS_FILE = getWorkingDirectory() .. '\\resource\\sa3dmap\\settings.ini'

local function loadSettings()
    local f = io.open(SETTINGS_FILE, 'r')
    if not f then return end
    for line in f:lines() do
        local k, v = line:match('^%s*([%w_]+)%s*=%s*(.-)%s*$')
        if k == 'radarZoom' then settings.radarZoom = math.max(0.5, math.min(2.5, tonumber(v) or 1))
        elseif k == 'radarSize' then settings.radarSize = math.max(0.6, math.min(2, tonumber(v) or 1))
        elseif k=='map3d' or k=='radar3d' or k=='wide' or k=='shadows' or k=='sunset' or k=='pools' or k=='labels' or k=='places' or k=='placesRadar' or k=='legend' then settings[k]=(v~='false')
        elseif k == 'hideCats' then settings.hideCats = v:gsub('[^%w_,]', '')
        elseif k == 'nightBrightness' then
            settings.nightBrightness = math.max(50, math.min(180, math.floor((tonumber(v) or 100) + .5)))
        elseif k == 'night' then settings.night = (v ~= 'false')
        elseif k == 'voice' then settings.voice = (v ~= 'false')
        elseif k == 'voicePack' then settings.voicePack = v
        elseif k == 'voiceVolume' then settings.voiceVolume = math.max(0, math.min(100, math.floor((tonumber(v) or 80) + .5)))
        elseif k == 'autopilot' then settings.autopilot = (v == 'true')
        elseif k == 'autopilotKey' then settings.autopilotKey = tonumber(v) or settings.autopilotKey
        end
    end
    f:close()
end

local function saveSettings()
    local f = io.open(SETTINGS_FILE, 'w')
    if not f then return end
    f:write(string.format('radarZoom=%.2f\nautopilot=%s\nautopilotKey=%d\nnight=%s\nnightBrightness=%d\n', settings.radarZoom, tostring(settings.autopilot), settings.autopilotKey, tostring(settings.night), settings.nightBrightness))
    f:write('map3d=',tostring(settings.map3d),'\nradar3d=',tostring(settings.radar3d),'\n')
    f:write('wide=',tostring(settings.wide),'\nradarSize=',string.format('%.2f',settings.radarSize),'\n')
    f:write('voice=', tostring(settings.voice), '\nvoiceVolume=', string.format('%d', settings.voiceVolume), '\nvoicePack=', settings.voicePack, '\n')
    for _,opt in ipairs(data.fx) do f:write(opt[1], '=', tostring(settings[opt[1]]), '\n') end
    for _,k in ipairs({'places','placesRadar','legend','hideCats'}) do f:write(k, '=', tostring(settings[k]), '\n') end
    f:close()
end

-------------------------------------------------------------------------------
-- Озвучка автопилота: moonloader\autopilot_sounds\<набор>\start*.mp3, finish*.mp3 (или wav, ogg)
-------------------------------------------------------------------------------
data.voice = { packs = {}, nextScan = 0, queue = nil, stream = nil, err = nil }
;(function()
local voice = data.voice
ffi.cdef[[
typedef struct {
    uint32_t attr; uint32_t times[6]; uint32_t sizeHigh, sizeLow, res0, res1;
    uint16_t name[260]; uint16_t alt[14]; uint32_t tail[4];
} S3D_FINDDATA;
void* __stdcall S3D_FindFirst(const uint16_t*, S3D_FINDDATA*) __asm__("FindFirstFileW");
int __stdcall S3D_FindNext(void*, S3D_FINDDATA*) __asm__("FindNextFileW");
int __stdcall S3D_FindClose(void*) __asm__("FindClose");
int __stdcall S3D_MkDir(const uint16_t*, void*) __asm__("CreateDirectoryW");
uint32_t __stdcall S3D_ShortPath(const uint16_t*, uint16_t*, uint32_t) __asm__("GetShortPathNameW");
int __stdcall S3D_ToWide(uint32_t, uint32_t, const char*, int, uint16_t*, int) __asm__("MultiByteToWideChar");
int __stdcall S3D_FromWide(uint32_t, uint32_t, const uint16_t*, int, char*, int, const char*, int*) __asm__("WideCharToMultiByte");
]]
local K, ANSI, UTF8 = ffi.C, 0, 65001
local function wide(s, cp)
    local n = K.S3D_ToWide(cp, 0, s, #s, nil, 0)
    local w = ffi.new('uint16_t[?]', n + 1)
    K.S3D_ToWide(cp, 0, s, #s, w, n)
    return w
end
local function narrow(w, cp)
    local lost = ffi.new('int[1]')
    local used = cp == ANSI and lost or nil
    local n = K.S3D_FromWide(cp, 0, w, -1, nil, 0, nil, nil)
    if n <= 0 then return '', true end
    local b = ffi.new('char[?]', n)
    K.S3D_FromWide(cp, 0, w, -1, b, n, nil, used)
    return ffi.string(b), lost[0] ~= 0
end
-- путь для loadAudioStream (ANSI); имя с буквами не из кодировки системы - через короткое имя
local function ansiPath(path)
    local w = wide(path, UTF8)
    local s, lost = narrow(w, ANSI)
    if not lost then return s end
    local b = ffi.new('uint16_t[1024]')
    local n = K.S3D_ShortPath(w, b, 1024)
    if n == 0 or n >= 1024 then return nil end
    s, lost = narrow(b, ANSI)
    return not lost and s or nil
end
local function lower(s)
    s = s:lower():gsub('\208([\144-\159])', function(c) return '\208' .. string.char(c:byte() + 32) end)
    return (s:gsub('\208([\160-\175])', function(c) return '\209' .. string.char(c:byte() - 32) end))
end
local function list(dir, fn)
    local fd = ffi.new('S3D_FINDDATA')
    local h = K.S3D_FindFirst(wide(dir .. '\\*', UTF8), fd)
    if h == ffi.cast('void*', -1) then return end
    repeat
        local name = narrow(fd.name, UTF8)
        if name ~= '.' and name ~= '..' then fn(name, bit.band(fd.attr, 16) ~= 0) end
    until K.S3D_FindNext(h, fd) == 0
    K.S3D_FindClose(h)
end

local root = narrow(wide(getWorkingDirectory(), ANSI), UTF8) .. '\\autopilot_sounds'
local EXT = { mp3 = true, wav = true, ogg = true }
local PREFIX = { { 'start', 'start' }, { 'старт', 'start' }, { 'начало', 'start' },
    { 'finish', 'finish' }, { 'end', 'finish' }, { 'финиш', 'finish' }, { 'конец', 'finish' } }

voice.scan = function()
    K.S3D_MkDir(wide(root, UTF8), nil)
    local packs = {}
    list(root, function(name, isDir)
        if not isDir then return end
        local pk = { name = name, start = {}, finish = {} }
        list(root .. '\\' .. name, function(file, sub)
            local low = lower(file)
            if sub or not EXT[low:match('%.(%w+)$') or ''] then return end
            for _, p in ipairs(PREFIX) do
                if low:sub(1, #p[1]) == p[1] then
                    local l = pk[p[2]]; l[#l + 1] = root .. '\\' .. name .. '\\' .. file
                    break
                end
            end
        end)
        packs[#packs + 1] = pk
    end)
    table.sort(packs, function(a, b) return lower(a.name) < lower(b.name) end)
    voice.packs = packs
end

-- выбранный набор и его номер; если папку удалили - первый из имеющихся
voice.current = function()
    for i, pk in ipairs(voice.packs) do if pk.name == settings.voicePack then return pk, i end end
    return voice.packs[1], 1
end

voice.select = function(step)
    local n = #voice.packs
    if n == 0 then return end
    local _, i = voice.current()
    settings.voicePack = voice.packs[(i - 1 + step) % n + 1].name
    voice.err = nil
end

voice.stop = function()
    voice.queue, voice.want = nil, nil
    if voice.stream then
        pcall(setAudioStreamState, voice.stream, 0)
        pcall(releaseAudioStream, voice.stream)
        voice.stream = nil
    end
end

voice.volume = function()
    if voice.stream then pcall(setAudioStreamVolume, voice.stream, settings.voiceVolume / 100) end
end

-- Выравнивание громкости: файл декодируется (bass.dll игры), речь усиливается до обычного
-- уровня, пики мягко ограничиваются; играет готовый WAV. Исходные файлы не меняются
ffi.cdef[[
typedef struct { uint32_t freq, chans, flags, ctype, origres, plugin, sample; const char* filename; } S3D_BASSINFO;
uint32_t __stdcall S3D_BassOpen(int, const void*, uint64_t, uint64_t, uint32_t) __asm__("BASS_StreamCreateFile");
int __stdcall S3D_BassInfo(uint32_t, S3D_BASSINFO*) __asm__("BASS_ChannelGetInfo");
uint32_t __stdcall S3D_BassData(uint32_t, void*, uint32_t) __asm__("BASS_ChannelGetData");
int __stdcall S3D_BassFree(uint32_t) __asm__("BASS_StreamFree");
]]
local LOUD_DIR = getWorkingDirectory() .. '\\resource\\sa3dmap\\voice'
local TARGET, MAX_GAIN, KNEE = 10 ^ (-16 / 20), 60, 0.7
local MAX_SECONDS = 30   -- длинные файлы играются как есть
local deadline
local function breathe() if deadline and os.clock() >= deadline then coroutine.yield() end end
local function normalized(path, LOUD)
    local B = ffi.load('bass')
    local st = B.S3D_BassOpen(0, wide(path, UTF8), 0, 0, 0x80200100)   -- UNICODE | DECODE | FLOAT
    if st == 0 then return nil end
    local info, parts, total = ffi.new('S3D_BASSINFO'), {}, 0
    local ok = B.S3D_BassInfo(st, info) ~= 0 and info.freq > 0 and info.chans > 0 and info.chans <= 8
    local rate, ch = tonumber(info.freq), tonumber(info.chans)
    while ok do
        local buf = ffi.new('float[16384]')
        local n = B.S3D_BassData(st, buf, 0x40000000 + 65536)
        if n == 0xFFFFFFFF or n == 0 then break end
        n = math.floor(n / 4)
        parts[#parts + 1] = { buf, n }; total = total + n
        breathe()
        if total > rate * ch * MAX_SECONDS then ok = false end
    end
    B.S3D_BassFree(st)
    if not ok or total == 0 then return nil end
    -- громкость речи: средняя энергия блоков, без тишины между словами
    local block, sum, cnt, e, top = math.floor(rate * ch / 10), 0, 0, {}, 0
    for _, p in ipairs(parts) do
        for i = 0, p[2] - 1 do
            local v = p[1][i]
            sum, cnt = sum + v * v, cnt + 1
            if cnt == block then e[#e + 1] = sum / cnt; top = math.max(top, sum / cnt); sum, cnt = 0, 0 end
            if i % 2048 == 0 then breathe() end
        end
    end
    if cnt > 0 and #e == 0 then e[1] = sum / cnt; top = e[1] end
    local s, n = 0, 0
    for _, v in ipairs(e) do if v > top * 0.03 then s, n = s + v, n + 1 end end
    if n == 0 or s <= 0 then return nil end
    local gain = math.min(MAX_GAIN, TARGET / math.sqrt(s / n))
    local pcm, k = ffi.new('int16_t[?]', total), 0
    for _, p in ipairs(parts) do
        for i = 0, p[2] - 1 do
            local v = p[1][i] * gain
            local a = math.abs(v)
            if a > KNEE then
                a = KNEE + (0.97 - KNEE) * (1 - math.exp(-(a - KNEE) / (0.97 - KNEE)))
                v = v < 0 and -a or a
            end
            pcm[k] = v * 32767; k = k + 1
            if i % 2048 == 0 then breathe() end
        end
    end
    local bytes = total * 2
    local hd = ffi.new('uint32_t[11]', 0x46464952, 36 + bytes, 0x45564157, 0x20746D66, 16,
        1 + ch * 65536, rate, rate * ch * 2, ch * 2 + 16 * 65536, 0x61746164, bytes)
    local f = io.open(LOUD, 'wb')
    if not f then return nil end
    f:write(ffi.string(hd, 44), ffi.string(pcm, bytes))
    f:close()
    return LOUD
end

-- готовые громкие копии: ready[файл] = путь к WAV (или сам файл, если обработать нельзя).
-- Готовятся заранее и по частям, чтобы не задерживать кадр; на диске переживают перезапуск
local ready, job, queue = {}, nil, {}
local function stampOf(file)
    local fd = ffi.new('S3D_FINDDATA')
    local h = K.S3D_FindFirst(wide(file, UTF8), fd)
    if h == ffi.cast('void*', -1) then return nil end
    K.S3D_FindClose(h)
    return string.format('%s|%.0f|%.0f|%.0f', file, fd.sizeLow, fd.times[4], fd.times[5])
end
local function cacheName(stamp)
    local a, b = 5381, 52711
    for i = 1, #stamp do a = (a * 33 + stamp:byte(i)) % 4294967296; b = (b * 31 + stamp:byte(i)) % 4294967296 end
    return string.format('%s\\%08x%08x.wav', LOUD_DIR, a, b)
end
local function prepare(file, first)
    local stamp = stampOf(file)
    if not stamp then return nil end
    if ready[stamp] then return ready[stamp] end
    if job and job.stamp == stamp then return nil end
    for i, q in ipairs(queue) do
        if q.stamp == stamp then
            if first and i > 1 then table.remove(queue, i); table.insert(queue, 1, q) end
            return nil
        end
    end
    table.insert(queue, first and 1 or #queue + 1, { stamp = stamp, file = file })
    return nil
end
-- все файлы выбранного набора
voice.warm = function()
    local pk = settings.voice and settings.autopilot and voice.current()
    if not pk then return end
    for _, kind in ipairs({ 'start', 'finish' }) do for _, file in ipairs(pk[kind]) do prepare(file) end end
end
local function work()
    if not job then
        job = table.remove(queue, 1)
        if not job then return end
        job.out = cacheName(job.stamp)
        local f = io.open(job.out, 'rb')
        if f then f:close(); ready[job.stamp] = job.out; job = nil; return end
        K.S3D_MkDir(wide(LOUD_DIR, ANSI), nil)
        job.co = coroutine.create(normalized)
    end
    deadline = os.clock() + 0.002
    local ok, res = coroutine.resume(job.co, job.file, job.out)
    data.ffiHome()
    deadline = nil
    if ok and coroutine.status(job.co) ~= 'dead' then return end
    if not ok then print('[SA 3D Map] sound normalization: ' .. tostring(res)); res = nil end
    ready[job.stamp] = res or ansiPath(job.file) or ''
    job = nil
end

local function start(path)
    local ok, h = pcall(loadAudioStream, path)
    if not ok or not h or h == 0 then
        voice.err = 'не удалось открыть звук'
        print('[SA 3D Map] autopilot sound failed: ' .. path .. ' ' .. tostring(h))
        return
    end
    voice.stream = h
    voice.volume()
    pcall(setAudioStreamState, h, 1)
end

-- kind: 'start' | 'finish'; несколько файлов (start1, start2...) чередуются случайно
voice.play = function(kind)
    voice.stop()
    voice.err = nil
    local pk = voice.current()
    local files = pk and pk[kind]
    if not files or #files == 0 then return false end
    voice.want = files[math.random(#files)]   -- зазвучит, как только готова громкая копия
    prepare(voice.want, true)
    return true
end

-- событие поездки: звучит, когда игра не на паузе (поездку запускают и из меню карты)
voice.event = function(kind) voice.stop(); if settings.voice then voice.queue = kind end end
voice.update = function()
    local now = os.clock()
    if now >= (voice.nextWarm or 0) then
        voice.nextWarm = now + 5
        pcall(voice.scan)
        pcall(voice.warm)
    end
    if voice.queue and not isPauseMenuActive() then
        local kind = voice.queue
        voice.queue = nil
        if settings.voice then voice.play(kind) end
    end
    work()
    if voice.want then
        local path = prepare(voice.want, true)
        if path then voice.want = nil; start(path) end
    end
end
end)()-------------------------------------------------------------------------------
-- Автопилот: машина игрока сама едет по маршруту до метки
-------------------------------------------------------------------------------
-- задача игры "ехать к точке" (опкод 05D1) получает точки нашего маршрута по очереди
-- чат SA-MP ждёт текст в CP1251, а скрипт сохранён в UTF-8
local function toCP1251(s)
    return (s:gsub('[\208\209][\128-\191]', function(ch)
        local b1, b2 = ch:byte(1, 2)
        local u = (b1 - 0xC0) * 64 + (b2 - 0x80)
        if u >= 0x410 and u <= 0x44F then return string.char(u - 0x410 + 0xC0) end
        if u == 0x401 then return '\168' end
        if u == 0x451 then return '\184' end
        return '?'
    end))
end
local function chat(msg, color)
    if sampAddChatMessage then sampAddChatMessage(toCP1251(msg), color or -1) end
end
local ap, apStop, apStart, apToggle, apUpdate
do
local AP_SPEED = 22          -- крейсерская скорость
-- на свободной дороге - стиль 4 (держит полосу, светофоры не ждёт); он тормозит за машинами,
-- поэтому при помехе впереди включается стиль 2 - объезжать
local AP_STYLE, AP_AVOID = 4, 2
local AP_AVOID_SPEED = 14    -- скорость на объезде
local AP_LOOKAHEAD = 60      -- точка цели - на столько метров вперёд по маршруту
ap = { running = false, status = '', tx = nil, ty = nil, tz = nil, route = nil }

local function playerCar()
    if not isCharInAnyCar(PLAYER_PED) then return nil end
    local car = storeCarCharIsInNoSave(PLAYER_PED)
    if not car or getDriverOfCar(car) ~= PLAYER_PED then return nil end
    return car
end

-- вернуть машину игроку: задача "ехать к точке" переводит машину под управление ИИ
-- (статус CEntity "физика"), и после снятия задачи руль не слушается, пока не пересядешь
local function giveCarBack(car)
    pcall(clearCharTasks, PLAYER_PED)
    if not car then return end
    pcall(function()
        local p = getCarPointer(car)
        if p and p ~= 0 then
            local b = memory.getuint8(p + 0x36, false)
            memory.setuint8(p + 0x36, bit.band(b, 7), false)   -- m_nStatus (биты 3..7) = STATUS_PLAYER
        end
    end)
    pcall(warpCharIntoCar, PLAYER_PED, car)   -- то же, что перезаход в машину, но без анимации
end

apStop = function(reason)
    if ap.running then
        local ok, car = pcall(playerCar)
        giveCarBack(ok and car or nil)
    end
    ap.running = false
    ap.tx, ap.ty, ap.tz, ap.route = nil, nil, nil, nil
    ap.status = reason or ''
end

-- есть ли машина на пути: прямо перед капотом или у линии маршрута (для поворотов)
local function carAhead(car, r, px, py, pz)
    local h = math.rad(getCarHeading(car))
    local fx, fy = -math.sin(h), math.cos(h)
    for _, c in ipairs(getAllVehicles()) do
        if c ~= car and doesVehicleExist(c) then
            local x, y, z = getCarCoordinates(c)
            local dx, dy = x - px, y - py
            local f, side = dx * fx + dy * fy, math.abs(dx * fy - dy * fx)
            if math.abs(z - pz) < 4 and f > 0 and f < 45 and side < 45 then
                if f < 35 and side < 2.6 then return true end
                local ch = math.rad(getCarHeading(c))
                local oncoming = -math.sin(ch) * fx + math.cos(ch) * fy < -0.5 and getCarSpeed(c) > 3
                if not oncoming then
                    local acc = 0
                    for i = r.from, r.n - 1 do
                        local ax, ay = r.x[i], r.y[i]
                        local ex, ey = r.x[i + 1] - ax, r.y[i + 1] - ay
                        local l2 = ex * ex + ey * ey
                        local t = l2 > 0 and math.max(0, math.min(1, ((x - ax) * ex + (y - ay) * ey) / l2)) or 0
                        if (ax + ex * t - x) ^ 2 + (ay + ey * t - y) ^ 2 < 4.5 * 4.5 then return true end
                        acc = acc + math.sqrt(l2)
                        if acc > 45 then break end
                    end
                end
            end
        end
    end
    return false
end
apStart = function()
    if not settings.autopilot then ap.status = 'автопилот выключен в настройках'; return end
    if not route and not road.job then ap.status = 'поставьте метку на карте'; return end
    local ok, car = pcall(playerCar)
    if not ok or not car then ap.status = 'сядьте за руль'; return end
    ap.running = true
    ap.tx, ap.route = nil, nil
    ap.style, ap.avoidUntil, ap.slowSince, ap.lastPush = nil, 0, nil, 0
    ap.status = 'едем к метке'
    data.voice.event('start')
end

apToggle = function()
    if ap.running then apStop('остановлен'); data.voice.stop() else apStart() end
end

-- точка на маршруте в AP_LOOKAHEAD метрах впереди игрока
local function apTarget(r, px, py)
    local i = math.max(1, r.from)
    local acc = 0
    local lx, ly = px, py
    for j = i + 1, r.n do
        local dx, dy = r.x[j] - lx, r.y[j] - ly
        acc = acc + math.sqrt(dx * dx + dy * dy)
        lx, ly = r.x[j], r.y[j]
        if acc >= AP_LOOKAHEAD then return r.x[j], r.y[j], r.z[j] end
    end
    return r.x[r.n], r.y[r.n], r.z[r.n]
end

-- вызывается из main() несколько раз в секунду
apUpdate = function(px, py, pz)
    if not ap.running or isPauseMenuActive() then return end
    if not settings.autopilot then apStop('автопилот выключен в настройках'); return end
    local ok, car = pcall(playerCar)
    if not ok or not car then apStop('вы не за рулём'); return end
    local r = route
    if not r and road.job then return end   -- маршрут ещё считается
    if not r then apStop('метка убрана'); return end
    local ex, ey = r.x[r.n] - px, r.y[r.n] - py
    if ex * ex + ey * ey < 20 * 20 then apStop('приехали'); data.voice.event('finish'); return end
    local tx, ty, tz = apTarget(r, px, py)
    -- новая точка - только когда старая почти достигнута или маршрут перестроен
    local need = ap.tx == nil or ap.route ~= r
    if not need then
        local dx, dy = ap.tx - px, ap.ty - py
        need = dx * dx + dy * dy < 35 * 35
    end
    local now = os.clock()
    local okA, ahead = pcall(carAhead, car, r, px, py, pz)
    if okA and ahead then ap.avoidUntil = math.max(ap.avoidUntil, now + 2.5) end
    -- стоим, хотя должны ехать: объезжать, а если и это не помогло - немного сдать назад
    if getCarSpeed(car) < 1 then ap.slowSince = ap.slowSince or now else ap.slowSince = nil end
    local slow = ap.slowSince and now - ap.slowSince or 0
    if slow > 2 then ap.avoidUntil = math.max(ap.avoidUntil, now + 6) end
    if slow > 5 and now - ap.lastPush > 4 then
        ap.lastPush, need = now, true
        pcall(setCarForwardSpeed, car, -5)
    end
    local style = now < ap.avoidUntil and AP_AVOID or AP_STYLE
    if style ~= ap.style then need = true end
    if need then
        local okT, err = pcall(taskCarDriveToCoord, PLAYER_PED, car, tx, ty, tz, style == AP_AVOID and AP_AVOID_SPEED or AP_SPEED, 0, 0, style)        if not okT then apStop('ошибка: ' .. tostring(err)); return end
        ap.tx, ap.ty, ap.tz, ap.route, ap.style = tx, ty, tz, r, style
    end
end

end

addEventHandler('onScriptTerminate', function(scr)
    if scr == script.this then pcall(data.menuBack, false) end
    if scr == script.this then
        apStop()
        data.voice.stop()
        removeRadarHook()
        pcall(data.arz.remove)
        releaseAll()
    end
end)

-------------------------------------------------------------------------------
-- Интерфейс
-------------------------------------------------------------------------------
local function U32(r, g, b, a)
    local v = bit.bor(bit.lshift(a or 255, 24), bit.lshift(b, 16), bit.lshift(g, 8), r)
    if v < 0 then v = v + 4294967296 end
    return v
end
local C_WHITE = U32(255, 255, 255)
local C_PLAYER = U32(70, 150, 255)
local C_MARK = U32(235, 70, 80)
local C_TEXT = U32(245, 240, 245)
local C_DARK = U32(30, 22, 40, 215)
local C_ACCENT = U32(103,177,255)
local C_BG_TOP = U32(18,24,32)
local C_BG_BOT = U32(9,13,19)
local V_ACCENT = imgui.ImVec4(0.965, 0.77, 0.63, 1)

local fonts = { body = nil, title = nil, scale = 1 }
local fullscreen = false
local cmdOpen = false
local lastFrame = 0
local keyPrev = {}
local A, B, C = imgui.ImVec2(0, 0), imgui.ImVec2(0, 0), imgui.ImVec2(0, 0)
local UV0, UV1 = imgui.ImVec2(0, 0), imgui.ImVec2(1, 1)

local function clamp(v, a, b) if v < a then return a elseif v > b then return b end return v end

local function keyPressed(k)
    local down = isKeyDown(k)
    local was = keyPrev[k]
    keyPrev[k] = down
    return down and not was
end

local function playerPos()
    local ok, x, y, z = pcall(getCharCoordinates, PLAYER_PED)
    if ok and x then return x, y, z end
    return nil
end

-- номер метки игрока в меню игры (FrontEndMenuManager 0xBA6748 + 0x2C, m_nTargetBlipIndex)
local WAYPOINT_HANDLE_ADDR = 0xBA6774
local function waypointHandle()
    local ok, h = pcall(memory.getint32, WAYPOINT_HANDLE_ADDR, false)
    return ok and h or 0
end
-- снять метку так же, как это делает меню игры: убрать значок и обнулить номер
local function killWaypoint()
    local h = waypointHandle()
    if h ~= 0 then
        if removeBlip then pcall(removeBlip, h) end
        pcall(memory.setint32, WAYPOINT_HANDLE_ADDR, 0, false)
    end
    if removeWaypoint then pcall(removeWaypoint) end
end

local function waypointPos()
    if not getTargetBlipCoordinates then return nil end
    if waypointHandle() == 0 then return nil end
    local ok, res, x, y = pcall(getTargetBlipCoordinates)
    if ok and res then return x, y end
    return nil
end

-- Игра сама обрабатывает ПКМ/T на своей (невидимой) карте меню: ставит или снимает свою метку
-- в другом месте. Поэтому после клика полсекунды держим нужный результат: наша метка
-- в нашей точке или никакой метки.
local wpPrevX, wpPrevY = nil, nil   -- метка на прошлом кадре
local function holdWaypoint(x, y)
    data.hold = { x = x, y = y, t0 = os.clock() }
    data.holdStep()
end
data.holdStep = function()   -- полсекунды следим, чтобы игра не вернула прежнюю метку
    local h = data.hold
    if not h then return end
    if os.clock() - h.t0 >= 0.5 then data.hold = nil; return end
    local x, y = h.x, h.y
    do
        do
            local ok, res, cx, cy = pcall(getTargetBlipCoordinates)
            local has = ok and res and waypointHandle() ~= 0
            if x then
                if not has or math.abs(cx - x) > 1 or math.abs(cy - y) > 1 then
                    if has then killWaypoint() end
                    if placeWaypoint then pcall(placeWaypoint, x, y, groundZ(x, y)) end
                end
            elseif has or waypointHandle() ~= 0 then
                killWaypoint()
            end
        end
    end
end
local function setWaypoint(x, y) holdWaypoint(x, y) end
local function clearWaypoint() holdWaypoint(nil, nil) end
-- В меню игры клик по странице карты ниже 388-й строки (из 448) означает "назад".
-- Под нашей картой этой кнопки нет, поэтому граница уносится за экран.
function data.menuBack(off)
    local at, from, to = 0x5801B2, 0x43C20000, 0x49742400   -- push 388.0 -> push 1000000.0
    if not off then from, to = to, from end
    if memory.getuint8(at - 1, true) == 0x68 and memory.getint32(at, true) == from then
        memory.setint32(at, to, true)
    end
end
-- Клиент Arizona рисует карту в своём меню: на каждом кадре сам вызывает CMenuManager::PrintMap
-- (0x575130), а признак меню игры включает только на время вызова. Поэтому в первый вызов внутри
-- PrintMap (0x575141 -> 0x53FB70) ставится счётчик: "inc [n]; jmp 0x53FB70". Растёт - карта открыта.
data.arz = { AT = 0x575141, FN = 0x53FB70, calls = 0, idle = 99 }
pcall(ffi.cdef, 'void* __stdcall S3D_VirtualAlloc(void*, size_t, uint32_t, uint32_t) __asm__("VirtualAlloc");')
function data.arz.install()
    local a = data.arz
    if a.hooked or not getModuleHandle or getModuleHandle('arizona.asi') == 0 then return end
    if memory.getuint8(a.AT, true) ~= 0xE8 or memory.getint32(a.AT + 1, true) ~= a.FN - (a.AT + 5) then
        print('[SA 3D Map] Arizona map: unexpected code, not hooked')
        return
    end
    if not a.mem then
        local m = ffi.C.S3D_VirtualAlloc(nil, 64, 0x3000, 0x40)   -- MEM_COMMIT + MEM_RESERVE, PAGE_EXECUTE_READWRITE
        if m == nil then return end
        a.mem = tonumber(ffi.cast('uintptr_t', m))
        a.count = ffi.cast('volatile uint32_t*', a.mem + 32)
        local c = ffi.cast('uint8_t*', a.mem)
        c[0], c[1] = 0xFF, 0x05                                   -- inc dword [count]
        ffi.cast('uint32_t*', a.mem + 2)[0] = a.mem + 32
        c[6] = 0xE9                                               -- jmp FN
        ffi.cast('int32_t*', a.mem + 7)[0] = bit.tobit(a.FN - (a.mem + 11))
    end
    a.calls = a.count[0]
    memory.setint32(a.AT + 1, bit.tobit(a.mem - (a.AT + 5)), true)
    a.hooked = true
    print('[SA 3D Map] Arizona map: hooked')
end
function data.arz.remove()
    local a = data.arz
    if not a.hooked then return end
    a.hooked, a.idle = false, 99
    -- место мог занять кто-то ещё: тогда не трогаем
    if memory.getint32(a.AT + 1, true) == bit.tobit(a.mem - (a.AT + 5)) then
        memory.setint32(a.AT + 1, a.FN - (a.AT + 5), true)
    end
end
function data.arz.step()   -- раз в кадр
    local a = data.arz
    if not a.hooked then return end
    local n = a.count[0]
    if n ~= a.calls then a.calls, a.idle = n, 0 else a.idle = a.idle + 1 end
end
local function menuMapActive()
    if settings.map3d and data.arz.idle < 3 then return true end
    if not settings.map3d or not isPauseMenuActive() then return false end
    return memory.getint8(MENU_PAGE_ADDR, false) == MENU_MAP_PAGE
end

local function shouldShow()
    return cmdOpen or menuMapActive()
end

local function wholePpm(cw, ch) return math.min(cw, ch) / 6300 end

local function centerOn(x, y, z)
    data.poi.fly = nil
    view.x, view.y = x, y
    view.z = z or groundZ(x, y)
end

local zHold = nil   -- вид карты до зажатия Z
local function handleInput(io, p, hovered, active, cx0, cy0, cw, ch)
    local dt = math.min(io.DeltaTime, 0.1)
    local shift = isKeyDown(vk.VK_SHIFT)
    local cs, sn, ct, st = projector(view)
    data.poi.flyStep(hovered and io.MouseWheel ~= 0 or active and imgui.IsMouseDown(0))
    if active and imgui.IsMouseDown(0) then
        local d = io.MouseDelta
        if shift then
            view.yaw = view.yaw + d.x * 0.3
            view.tilt = clamp(view.tilt - d.y * 0.3, 20, 90)
        else
            local drx = -d.x / view.ppm
            local dry = d.y / (view.ppm * math.max(st, 0.05))
            view.x = view.x + drx * cs + dry * sn
            view.y = view.y - drx * sn + dry * cs
        end
    end
    -- щелчок без движения мыши: выбрать значок под курсором
    if hovered and imgui.IsMouseClicked(0) and settings.places then
        data.poi.press = { io.MousePos.x, io.MousePos.y, os.clock() }
    elseif data.poi.press and not imgui.IsMouseDown(0) then
        local q = data.poi.press
        data.poi.press = nil
        if math.abs(io.MousePos.x - q[1]) + math.abs(io.MousePos.y - q[2]) < 5 and os.clock() - q[3] < 0.5 then data.poi.clickMap(q[1], q[2]) end
    end
    if hovered and io.MouseWheel ~= 0 then
        -- зум вокруг курсора: точка под курсором остаётся на месте
        local mx, my = io.MousePos.x - cx0, io.MousePos.y - cy0
        local q = { x = view.x, y = view.y, z = view.z, yaw = view.yaw, tilt = view.tilt, ppm = view.ppm, w = cw, h = ch }
        local gx, gy, gz = canvasToGround(q, mx, my)
        view.ppm = clamp(view.ppm * (1.25 ^ io.MouseWheel), wholePpm(cw, ch) * 0.85, MAX_PPM)
        local rx = (mx - cw / 2) / view.ppm
        local ry = ((ch / 2 - my) / view.ppm - (gz - view.z) * ct) / math.max(st, 0.05)
        view.x = gx - (rx * cs + ry * sn)
        view.y = gy - (-rx * sn + ry * cs)
    end
    local typing = data.poi.typing   -- пишется название метки: клавиши карты не работают
    local tPressed = not typing and keyPressed(vk.VK_T)
    local clicked = hovered and (imgui.IsMouseClicked(1) or tPressed) and p.valid
    -- ПКМ на своей карте меню игра обрабатывает сама: есть метка - снимает, нет - ставит свою.
    -- Иногда она успевает раньше нас, поэтому решение принимается по метке на прошлом кадре
    local wx, wy = wpPrevX, wpPrevY
    if not clicked then wpPrevX, wpPrevY = waypointPos() end
    if clicked then
        local mx, my = io.MousePos.x - cx0, io.MousePos.y - cy0
        local s = fonts.scale
        if wx then
            local sx, sy = worldToCanvas(p, wx, wy, groundZ(wx, wy))
            -- попадание в саму метку (остриё + круг) или в пределах 16 пикселей от её точки
            local dx, dy = mx - sx, my - sy
            local hit = (math.abs(dx) < 14 * s and my < sy + 8 * s and my > sy - 38 * s) or dx * dx + dy * dy < (16 * s) ^ 2
            print(string.format('[SA 3D Map] waypoint click: pin at %.0f,%.0f, mouse %.0f,%.0f, hit %s, handle %08X',
                sx, sy, mx, my, tostring(hit), bit.band(waypointHandle(), 0xFFFFFFFF)))
            if hit then
                clearWaypoint()
                return
            end
        end
        local gx, gy = canvasToGround(p, mx, my)
        setWaypoint(gx, gy)
    end
    if typing then return end
    if keyPressed(vk.VK_M) then   -- своя метка под курсором
        if hovered and p.valid then data.poi.newMine(canvasToGround(p, io.MousePos.x - cx0, io.MousePos.y - cy0))
        elseif settings.legend then data.poi.newMine(view.x, view.y) end
    end
    data.poi.keys()
    if isKeyDown(vk.VK_Q) then view.yaw = view.yaw - 60 * dt end
    if isKeyDown(vk.VK_E) then view.yaw = view.yaw + 60 * dt end
    if isKeyDown(vk.VK_W) then view.tilt = math.min(90, view.tilt + 40 * dt) end
    if isKeyDown(vk.VK_S) then view.tilt = math.max(20, view.tilt - 40 * dt) end
    local pan = 600 * dt / view.ppm
    local mvx, mvy = 0, 0
    if settings.legend then pan = 0 end   -- стрелки заняты списком мест
    if isKeyDown(vk.VK_LEFT) then mvx = mvx - pan end
    if isKeyDown(vk.VK_RIGHT) then mvx = mvx + pan end
    if isKeyDown(vk.VK_UP) then mvy = mvy + pan end
    if isKeyDown(vk.VK_DOWN) then mvy = mvy - pan end
    if mvx ~= 0 or mvy ~= 0 then
        data.poi.fly = nil
        view.x = view.x + mvx * cs + mvy * sn
        view.y = view.y - mvx * sn + mvy * cs
    end
    if isKeyDown(vk.VK_ADD) or isKeyDown(vk.VK_OEM_PLUS) then view.ppm = math.min(MAX_PPM, view.ppm * (1 + 1.5 * dt)) end
    if isKeyDown(vk.VK_SUBTRACT) or isKeyDown(vk.VK_OEM_MINUS) then view.ppm = math.max(wholePpm(cw, ch) * 0.85, view.ppm / (1 + 1.5 * dt)) end
    if keyPressed(vk.VK_R) then view.yaw, view.tilt = DEFAULT_YAW, DEFAULT_TILT end
    if keyPressed(vk.VK_F) then fullscreen = not fullscreen end
    if keyPressed(vk.VK_HOME) then local x, y, z = playerPos(); if x then centerOn(x, y, z) end end
    if keyPressed(vk.VK_END) then centerOn(0, 0, 0); view.yaw, view.tilt = 0, 90; view.ppm = wholePpm(cw, ch) end
    if keyPressed(vk.VK_3) then view.tilt = 90 end
    -- Z зажата: весь штат; отпущена - прежний вид
    if isKeyDown(vk.VK_Z) then
        if not zHold then
            zHold = {}
            for k2, v2 in pairs(view) do if type(v2) == 'number' then zHold[k2] = v2 end end
        end
        centerOn(0, 0, 0); view.yaw, view.tilt = 0, 90; view.ppm = wholePpm(cw, ch)
    elseif zHold then
        for k2, v2 in pairs(zHold) do view[k2] = v2 end
        zHold = nil
    end
    view.x = clamp(view.x, -3200, 3200)
    view.y = clamp(view.y, -3200, 3200)
    view.yaw = view.yaw % 360
end

local function drawMarkers(dl, p, cx0, cy0)
    local s = fonts.scale
    local px, py, pz = playerPos()
    if px then
        local sx, sy = worldToCanvas(p, px, py, pz)
        sx, sy = sx + cx0, sy + cy0
        local okh, hd = pcall(getCharHeading, PLAYER_PED)
        if okh and hd then
            local cs, sn, ct, st = projector(p)
            local h = math.rad(hd)
            local dx, dy = -math.sin(h), math.cos(h)
            local rx, ry = dx * cs - dy * sn, dx * sn + dy * cs
            local vx, vy = rx, -ry * st
            local l = math.sqrt(vx * vx + vy * vy)
            if l > 0.001 then
                vx, vy = vx / l, vy / l
                A.x, A.y = sx + vx * 17 * s, sy + vy * 17 * s
                B.x, B.y = sx - vy * 8 * s, sy + vx * 8 * s
                C.x, C.y = sx + vy * 8 * s, sy - vx * 8 * s
                lib.ImDrawList_AddTriangleFilled(dl, A, B, C, C_WHITE)
            end
        end
        A.x, A.y = sx, sy
        lib.ImDrawList_AddCircleFilled(dl, A, 9 * s, C_WHITE, 20)
        lib.ImDrawList_AddCircleFilled(dl, A, 6.5 * s, C_PLAYER, 20)
    end
    local wx, wy = waypointPos()
    if wx then
        local sx, sy = worldToCanvas(p, wx, wy, groundZ(wx, wy))
        sx, sy = sx + cx0, sy + cy0
        A.x, A.y = sx, sy
        B.x, B.y = sx - 7 * s, sy - 20 * s
        C.x, C.y = sx + 7 * s, sy - 20 * s
        lib.ImDrawList_AddTriangleFilled(dl, A, C, B, C_MARK)
        A.x, A.y = sx, sy - 24 * s
        lib.ImDrawList_AddCircleFilled(dl, A, 10 * s, C_MARK, 20)
        lib.ImDrawList_AddCircleFilled(dl, A, 4 * s, C_WHITE, 14)
    end
end

-------------------------------------------------------------------------------
-- Gang zones and captures from the server (live)
-------------------------------------------------------------------------------
local ZONE_PTS
-- ShowGangZone and FlashGangZone send ABGR (low byte red), as does the client pool.
local function abgrToZone(z,c)
    z.abgr=bit.tobit(c)
    z.r,z.g,z.b,z.a=bit.band(c,255),bit.band(bit.rshift(c,8),255),bit.band(bit.rshift(c,16),255),bit.rshift(c,24)
end

local function setZone(id, x0, y0, x1, y1, color)
    local z = { x0 = math.min(x0, x1), y0 = math.min(y0, y1), x1 = math.max(x0, x1), y1 = math.max(y0, y1) }
    abgrToZone(z, color)
    zones[id] = z
    data.zoneRevision = data.zoneRevision + 1
end

local function setZoneFlash(id, color)
    local z = zones[id]; if not z then return end
    data.zoneRevision = data.zoneRevision + 1
    if color then
        z.flash = {}
        abgrToZone(z.flash, color)
    else
        z.flash = nil
    end
end

local function clearZones()
    data.emptyPool, data.zoneStatus = nil, nil
    for k in pairs(zones) do zones[k] = nil end
    data.zoneRevision = data.zoneRevision + 1
end

-- SA-MP's own gang-zone pool (nil if unavailable)
local sampApi = nil
local function zonePool()
    if sampApi == nil then
        local ok, api = pcall(require, 'SA-MP API')
        sampApi = (ok and api) or false
    end
    if not sampApi then return nil end
    local okA, avail = pcall(sampApi.GetIsAvailable)
    if not okA or not avail then return nil end
    local okP, pool = pcall(function()
        local base = sampApi.Get().pBase
        if base == nil or base.pPools == nil then return nil end
        return base.pPools.pGangzone
    end)
    if not okP or pool == nil then return nil end
    return pool
end

-- Reconcile a complete snapshot. Keep event data if the pool is unavailable.
local function readZonePool()
    local pool = zonePool()
    if not pool then return 'events' end
    local snapshot, count = {}, 0
    for id=0,1023 do
        local listed = pool.iIsListed[id]
        if listed ~= 0 then
            if listed ~= 1 then return 'invalid list' end
            local g = pool.pGangzone[id]
            if g == nil then return 'pending' end
            local p = g.fPosition
            for k=0,3 do
                if not (math.abs(p[k]) < 1e6) then return 'invalid bounds' end
            end
            local row = {x0=math.min(p[0],p[2]), y0=math.min(p[1],p[3]),
                         x1=math.max(p[0],p[2]), y1=math.max(p[1],p[3]),
                         color=bit.tobit(tonumber(g.dwColor)), alt=bit.tobit(tonumber(g.dwAltColor))}
            snapshot[id],count = row,count+1
        end
    end
    if count==0 and next(zones) and not data.emptyPool then
        data.emptyPool=true
        return 'confirm empty'
    end
    data.emptyPool=nil
    local changes=0
    for id,old in pairs(zones) do
        if not snapshot[id] then
            zones[id]=nil
            data.zoneRevision=data.zoneRevision+1
            changes=changes+1
        end
    end
    for id,row in pairs(snapshot) do
        local old=zones[id]
        local color,alt=row.color,row.alt
        if alt==color or alt==0 then alt=nil end
        -- Some clients swap the two colours during an active flash.
        if old and old.flash and old.flash.abgr==color and old.abgr==alt then color,alt=alt,color end
        if not old or old.x0~=row.x0 or old.y0~=row.y0 or old.x1~=row.x1 or old.y1~=row.y1 or old.abgr~=color then
            setZone(id,row.x0,row.y0,row.x1,row.y1,color)
            changes=changes+1
        end
        local flash=zones[id].flash
        if (flash and flash.abgr or nil)~=alt and not (flash and flash.abgr==0 and row.alt==0) then
            setZoneFlash(id,alt)
            changes=changes+1
        end
    end
    return 'pool',count,changes
end

local function syncZones()
    local ok,status,count,changes=pcall(readZonePool)
    if not ok then status='events only' end
    local key=status..' '..tostring(count or '-')
    if data.zoneStatus~=key or (changes and changes>0 and os.clock()>=(data.zoneLogAt or 0)) then
        print('1.2 zones '..key..' updates='..tostring(changes or 0))
        data.zoneStatus, data.zoneLogAt=key,os.clock()+10
    end
end

local function hookZoneEvents()
    if data.eventsHooked then return end
    data.eventsHooked = true
    local ok, ev = pcall(require, 'samp.events')
    if not ok or not ev then return end
    local prevCreate, prevDestroy, prevFlash, prevStop = ev.onCreateGangZone, ev.onGangZoneDestroy, ev.onGangZoneFlash, ev.onGangZoneStopFlash
    ev.onCreateGangZone = function(id, s, e, color)
        pcall(setZone, id, s.x, s.y, e.x, e.y, color)
        if prevCreate then return prevCreate(id, s, e, color) end
    end
    ev.onGangZoneDestroy = function(id)
        zones[id] = nil
        data.zoneRevision = data.zoneRevision + 1
        if prevDestroy then return prevDestroy(id) end
    end
    ev.onGangZoneFlash = function(id, color)
        pcall(setZoneFlash, id, color)
        if prevFlash then return prevFlash(id, color) end
    end
    ev.onGangZoneStopFlash = function(id)
        pcall(setZoneFlash, id, nil)
        if prevStop then return prevStop(id) end
    end
    -- new connection (another server or reconnect): zones of the old one are gone
    local prevJoin, prevInit = ev.onSendClientJoin, ev.onInitGame
    ev.onSendClientJoin = function(...)
        clearZones()
        if prevJoin then return prevJoin(...) end
    end
    ev.onInitGame = function(...)
        clearZones()
        if prevInit then return prevInit(...) end
    end
end

-- All four corners use the same map plane, including at oblique angles.
local function drawZones(dl,p,cx0,cy0)
    if next(zones)==nil then return end
    if not ZONE_PTS then ZONE_PTS=ffi.new('ImVec2[4]') end
    local cs,sn,_,st=projector(p)
    local originX,originY=cx0+p.w*.5,cy0+p.h*.5
    local function point(i,x,y)
        local dx,dy=x-p.x,y-p.y
        ZONE_PTS[i].x=originX+(dx*cs-dy*sn)*p.ppm
        ZONE_PTS[i].y=originY-(dx*sn+dy*cs)*st*p.ppm
    end
    local blink=os.clock()%1<.5
    local border=U32(15,20,28,115)
    for _,z in data.orderedZones() do
        local c=(blink and z.flash) or z
        if c.a>0 then
            local dx,dy=(z.x0+z.x1)*.5-p.x,(z.y0+z.y1)*.5-p.y
            local w,h=(z.x1-z.x0)*.5,(z.y1-z.y0)*.5
            if math.abs(dx*cs-dy*sn)<=p.w/(2*p.ppm)+w*math.abs(cs)+h*math.abs(sn)
              and math.abs(dx*sn+dy*cs)<=p.h/(2*p.ppm*st)+w*math.abs(sn)+h*math.abs(cs) then
                if dl._VtxCurrentIdx>30000 then break end
                point(0,z.x0,z.y1);point(1,z.x1,z.y1)
                point(2,z.x1,z.y0);point(3,z.x0,z.y0)
                lib.ImDrawList_AddConvexPolyFilled(dl,ZONE_PTS,4,U32(c.r,c.g,c.b,c.a))
                lib.ImDrawList_AddPolyline(dl,ZONE_PTS,4,border,true,math.max(1,fonts.scale*.8))
            end
        end
    end
end

-------------------------------------------------------------------------------
-- Значки сервера и игры (дома, магазины, иконки SetPlayerMapIcon, метки игроков):
-- берутся прямо из таблицы блипов радара игры (CRadar::ms_RadarTrace)
-------------------------------------------------------------------------------
local drawBlips
;(function()   -- своя функция: у главной лимит в 200 локальных
ffi.cdef [[
typedef struct {
    uint32_t colour; uint32_t entity; float x, y, z; uint16_t counter; uint16_t _p1;
    float radius; uint16_t size; uint16_t _p2; uint32_t entryExit;
    uint8_t sprite; uint8_t flags; uint8_t flags2; uint8_t _p3;
} S3D_BLIP;
]]
local BLIPS = ffi.cast('S3D_BLIP*', 0xBA86F0)
-- CRadar::GetRadarTraceColour(colour, bright, friendly) -> 0xRRGGBBAA; так же цвет считает стандартная карта
local traceColour = ffi.cast('uint32_t(__cdecl*)(uint32_t, uint8_t, uint8_t)', 0x584770)

-------------------------------------------------------------------------------
-- Места: списки по серверам (resource\sa3dmap\places\<сервер>.txt), новые места с сервера
-- и свои метки (<сервер>_user.txt)
-------------------------------------------------------------------------------
data.poi = { list = {}, hidden = {}, gone = {}, names = {}, live = {}, liveVer = 0, ver = 0, title = '', mineIcons = { 'flag', 'house', 'star', '$', 'heart', 'car' },
    mineColors = { { 236, 88, 118 }, { 240, 150, 50 }, { 60, 185, 90 }, { 60, 140, 240 }, { 165, 90, 220 }, { 110, 118, 135 } } }
;(function()
local PL = data.poi
local DIR = getWorkingDirectory() .. '\\resource\\sa3dmap\\places\\'
-- id, название в списке, значок, цвет, радиус "это то же самое место" (м), название одного места
PL.cats = {
    { 'mine', 'Мои метки', 'flag', { 236, 88, 118 }, 0, 'Метка' },
    { 'hospital', 'Больницы', 'plus', { 230, 70, 80 }, 90, 'Больница' },
    { 'police', 'Полиция', 'star', { 50, 95, 210 }, 90, 'Полиция' },
    { 'gov', 'Мэрия и суд', 'flag', { 60, 120, 225 }, 60, 'Мэрия' },
    { 'bank', 'Банки', '$', { 70, 160, 80 }, 60, 'Банк' },
    { 'shop', 'Магазины 24/7', 'cart', { 60, 160, 110 }, 25, 'Магазин' },
    { 'gas', 'Заправки', 'pump', { 215, 120, 35 }, 60, 'Заправка' },
    { 'food', 'Закусочные', 'burger', { 240, 150, 50 }, 20, 'Закусочная' },
    { 'kiosk', 'Уличная еда', 'food', { 205, 140, 70 }, 12, 'Ларёк' },
    { 'bar', 'Бары и клубы', 'cocktail', { 165, 90, 220 }, 25, 'Бар' },
    { 'gun', 'Оружейные', 'gun', { 205, 95, 60 }, 25, 'Оружейный магазин' },
    { 'clothes', 'Магазины одежды', 'shirt', { 150, 100, 225 }, 25, 'Магазин одежды' },
    { 'acc', 'Аксессуары', 'bag', { 200, 90, 170 }, 20, 'Магазин аксессуаров' },
    { 'barber', 'Салоны красоты', 'scissors', { 190, 90, 200 }, 25, 'Салон красоты' },
    { 'gym', 'Спортзалы', 'dumbbell', { 130, 110, 220 }, 25, 'Спортзал' },
    { 'hotel', 'Отели', 'bed', { 70, 130, 200 }, 35, 'Отель' },
    { 'car', 'Автосалоны', 'car', { 40, 150, 175 }, 50, 'Автосалон' },
    { 'rent', 'Аренда транспорта', 'wheel', { 40, 165, 165 }, 30, 'Аренда транспорта' },
    { 'sto', 'Автосервисы', 'wrench', { 40, 165, 165 }, 30, 'Автосервис' },
    { 'school', 'Автошколы', 'wheel', { 60, 120, 225 }, 60, 'Автошкола' },
    { 'fire', 'Пожарные', 'fire', { 220, 80, 50 }, 60, 'Пожарная часть' },
    { 'casino', 'Казино', '$', { 200, 160, 40 }, 60, 'Казино' },
    { 'atm', 'Банкоматы', '$', { 90, 150, 110 }, 8, 'Банкомат' },
    { 'graf', 'Граффити', 'spray', { 40, 165, 165 }, 25, 'Граффити' },
    { 'houseG', 'Свободные дома', 'house', { 60, 185, 90 }, 2, 'Дом (свободен)' },
    { 'houseR', 'Занятые дома', 'house', { 225, 70, 70 }, 2, 'Дом (занят)' },
    { 'save', 'Дискеты', 'save', { 60, 120, 225 }, 5, 'Дискета' },
    { 'impound', 'Штрафстоянки', 'lock', { 40, 165, 165 }, 30, 'Штрафстоянка' },
    { 'truck', 'Дальнобойщики', 'truck', { 40, 165, 165 }, 30, 'Дальнобойщики' },
    { 'air', 'Аэропорты', 'plane', { 60, 120, 225 }, 60, 'Аэропорт' },
    { 'boat', 'Водный транспорт', 'anchor', { 40, 165, 165 }, 30, 'Лодки' },
    { 'place', 'Важные места', 'star', { 150, 110, 215 }, 20, 'Важное место' },
    { 'army', 'Армия', 'star', { 95, 125, 70 }, 60, 'Армия' },
    { 'news', 'Новости', 'note', { 215, 95, 150 }, 40, 'Новости' },
    { 'market', 'Рынки', 'bag', { 215, 140, 50 }, 30, 'Рынок' },
    { 'clean', 'Клининг', 'spray', { 80, 160, 205 }, 15, 'Клининг' },
    { 'bus', 'Автобусы', 'wheel', { 70, 140, 205 }, 20, 'Автовокзал' },
    { 'taxi', 'Такси', 'car', { 215, 165, 30 }, 20, 'Такси' },
    { 'mech', 'Механики', 'wrench', { 130, 135, 150 }, 20, 'Механики' },
    { 'deliv', 'Развозчики', 'bag', { 170, 125, 80 }, 20, 'Развозчик' },
    { 'job', 'Другие работы', 'brief', { 100, 140, 95 }, 20, 'Работа' },
    { 'crime', 'Криминал', 'lock', { 170, 60, 60 }, 20, 'Криминал' },
    { 'mafia', 'Мафии', 'gun', { 110, 80, 95 }, 40, 'Мафия' },
    { 'biker', 'Байкеры', 'wheel', { 145, 85, 55 }, 40, 'Байкеры' },
    { 'fun', 'Развлечения', 'heart', { 225, 85, 125 }, 20, 'Развлечение' },
    { 'quest', 'Квесты', '?', { 215, 165, 30 }, 5, 'Квест' },
    { 'fish', 'Рыбалка', 'anchor', { 60, 125, 200 }, 15, 'Рыбалка' },
    { 'flag', 'Флаги', 'flag', { 125, 125, 145 }, 5, 'Флаг' },
    { 'enemy', 'Опасность', '!', { 230, 70, 80 }, 5, 'Опасность' },
    { 'gang', 'Банды', 'flag', { 170, 80, 220 }, 5, 'Банда' },
    { 'biz', 'Другие бизнесы', 'brief', { 120, 125, 145 }, 20, 'Бизнес' },
    { 'unknown', 'Неизвестные', '?', { 125, 125, 145 }, 5, 'Неизвестная метка' },
}
-- виды, спрятанные на сервере с самого начала: щелчок по значку в списке их возвращает
local HIDE_AT = { evolve = { truck = true } }
-- группы в списке и порядок видов в них; остальное, в том числе виды с сервера, - в последней
local GROUPS = {
    { '', 'mine' },
    { 'ГОРОД', 'hospital', 'police', 'gov', 'army', 'news', 'bank', 'atm', 'school', 'fire', 'air', 'hotel', 'gym', 'place' },
    { 'БИЗНЕСЫ', 'shop', 'gas', 'food', 'kiosk', 'bar', 'gun', 'clothes', 'acc', 'barber', 'market', 'clean', 'biz' },
    { 'ТРАНСПОРТ', 'car', 'rent', 'sto', 'boat', 'impound' },
    { 'РАБОТА', 'bus', 'taxi', 'mech', 'deliv', 'truck', 'job', 'crime' },
    { 'ОРГАНИЗАЦИИ', 'gang', 'mafia', 'biker' },
    { 'ОТДЫХ', 'casino', 'fun', 'quest', 'fish' },
    { 'ПРОЧЕЕ', 'graf', 'houseG', 'houseR', 'save', 'flag', 'enemy', 'unknown' },
}
local groupOf, place = {}, {}
for g, t in ipairs(GROUPS) do for k = 2, #t do groupOf[t[k]] = t[1]; place[t[k]] = g * 100 + k end end
table.sort(PL.cats, function(a, b) return place[a[1]] < place[b[1]] end)
function PL.groupOf(id) return groupOf[id] or 'ПРОЧЕЕ' end
PL.cat = {}
for _, c in ipairs(PL.cats) do PL.cat[c[1]] = { id = c[1], title = c[2], glyph = c[3], rgb = c[4], radius = c[5], one = c[6] } end

-- серверы: что искать в названии, файл, подпись
local SERVERS = {
    { 'evolve', 'evolve', 'Evolve RP' }, { 'arizona', 'arizona', 'Arizona RP' },
    { 'advance', 'advance', 'Advance RP' }, { 'samp[%-_ ]?rp', 'samprp', 'Samp-RP' },
}
function PL.serverKey(name, addr)
    name = tostring(name or '')
    local low = name:lower()
    for _, s in ipairs(SERVERS) do if low:find(s[1]) then return s[2], s[3] end end
    if not addr or addr == '' then return nil end
    return 'server_' .. addr:gsub('[^%w]', '_'), 'Этот сервер'
end

local function lower(s)
    s = s:lower():gsub('\208([\144-\159])', function(c) return '\208' .. string.char(c:byte() + 32) end)
    s = s:gsub('\208([\160-\175])', function(c) return '\209' .. string.char(c:byte() - 32) end)
    return (s:gsub('\208\129', '\209\145'))
end
PL.lower = lower
-- текст сервера (CP1251) -> UTF-8
function PL.utf8(s)
    return (s:gsub('[\128-\255]', function(ch)
        local b, u = ch:byte()
        if b >= 0xC0 then u = b - 0xC0 + 0x410 elseif b == 0xA8 then u = 0x401 elseif b == 0xB8 then u = 0x451
        elseif b == 0xB9 then return '№' else return ' ' end
        return string.char(0xC0 + math.floor(u / 64), 0x80 + u % 64)
    end))
end
local function cut(s, n)   -- не больше n букв, не разрезая букву пополам
    local i, k = 1, 0
    while i <= #s do
        local b = s:byte(i)
        k = k + 1
        if k > n then return s:sub(1, i - 1) end
        i = i + (b < 128 and 1 or b < 224 and 2 or b < 240 and 3 or 4)
    end
    return s
end
PL.cut = cut
-- «№19. Продуктовый магазин» -> «Продуктовый магазин»: номер бизнеса в названии не нужен
function PL.noNumber(s)
    local t = s:gsub('^%s*\226\132\150%s*%d+%s*[%.%):]*%s*', '')
    return t:find('[%a\128-\255]') and t or s
end

local SKIP_TEXT = { ' дом ', ' дома ', ' квартир', ' гараж', ' подъезд', ' трейлер', ' лавка ', ' граффити ' }
local RULES = {
    { 'hospital', ' больниц', ' госпитал', ' медцентр', ' медицинский центр', ' hospital' },
    { 'police', ' полиц', ' лспд ', ' сфпд ', ' лвпд ', ' lspd ', ' sfpd ', ' lvpd ', ' rcpd ', ' фбр ', ' fbi ', ' police ' },
    { 'fire', ' пожарн' },
    { 'atm', ' банкомат', ' atm ' },
    { 'bank', ' банк ', ' bank ' },
    { 'school', ' автошкол' },
    { 'gov', ' мэрия ', ' мэрии ', ' правительств', ' здание суда ' },
    { 'gas', ' азс ', ' заправ', ' автозаправ', ' gas ', ' petrol ' },
    { 'car', ' автосалон' },
    { 'rent', ' аренда транспорт', ' аренда авто', ' аренда скутер', ' аренда мото', ' прокат ', ' каршеринг' },
    { 'sto', ' автомастер', ' сто ', ' тюнинг', ' автосервис', ' tuning ' },
    { 'gun', ' аммун', ' амуниц', ' оружейн', ' магазин оружия ', ' ammu', ' gun shop ' },
    { 'clothes', ' одежд', ' binco ', ' suburban ', ' sub urban ', ' victim ', ' prolaps ', ' didier ' },
    { 'acc', ' аксессуар' },
    { 'hotel', ' отель ', ' гостиниц', ' мотель ', ' hotel ', ' motel ' },
    { 'kiosk', ' ларек ', ' ларёк ', ' уличной едой ' },
    { 'food', ' закусочн', ' пиццер', ' pizza ', ' burger ', ' cluck', ' кафе ', ' ресторан', ' столовая ' },
    { 'gym', ' спортзал', ' тренажерный ', ' тренажёрный ', ' gym ' },
    { 'barber', ' парикмахер', ' барбершоп', ' салон красоты ', ' тату ' },
    { 'casino', ' казино ', ' casino ' },
    { 'bar', ' бар ', ' клуб ', ' стриптиз', ' паб ', ' таверна ', ' bar ', ' club ' },
    { 'shop', ' 24/7 ', ' 24-7 ', ' супермаркет', ' минимаркет', ' мини маркет', ' продуктов', ' магазин ' },
    { 'biz', ' бизнес ', ' предприятие ' },
}
-- строки с именами людей, ценами и подсказками в название не идут
local NOT_NAME = { 'владел', 'owner', 'хозя', 'арендатор', 'директор', 'замест', 'лидер', 'мафи', 'цена', 'стоим', 'налог', 'вход', 'закрыт', 'открыт',
    'нажм', 'введ', 'использ', 'чтобы', 'продук', 'товар', 'прода', 'купить', 'баланс', 'касс', '%$', 'руб', 'клавиш', '^%s*/' }
-- текст с сервера (уже UTF-8) -> категория, название; nil - это не место
function PL.classify(text)
    if #text > 600 then return nil end
    text = text:gsub('{%x%x%x%x%x%x}', ''):gsub('[\r\t]', ' ')
    local flat = ' ' .. lower(text):gsub('[^%w\128-\255/]', ' '):gsub('%s+', ' ') .. ' '
    for _, w in ipairs(SKIP_TEXT) do if flat:find(w, 1, true) then return nil end end
    local cat
    for _, r in ipairs(RULES) do
        for k = 2, #r do if flat:find(r[k], 1, true) then cat = r[1]; break end end
        if cat then break end
    end
    if not cat then return nil end
    local best
    for line in text:gmatch('[^\n]+') do
        local low = lower(line)
        local v = low:find('назван', 1, true) and line:match(':%s*(.+)$') or nil
        local named = v ~= nil
        v = (v or line):gsub('^[%s%[%]%-|*:]+', ''):gsub('[%s%[%]%-|*:]+$', '')
        local bad = #v < 3 or v:find('%a+_%a+') or not v:find('[%a\128-\255]')
        if not bad then for _, w in ipairs(NOT_NAME) do if low:find(w) then bad = true; break end end end
        if not bad and (named or not best) then best = v; if named then break end end
    end
    return cat, best and cut(best, 40) or PL.cat[cat].one
end

local function make(cat, name, x, y, z, src)
    local c = PL.cat[cat]
    return { cat = cat, name = name, x = x, y = y, z = z, rgb = c.rgb, glyph = c.glyph, short = true, src = src }
end
PL.all, PL.recheck, PL.notes = 0, {}, {}
local function changed(cat)
    PL.ver = PL.ver + 1
    if type(cat) == 'string' then PL.recheck[cat] = true; PL.learnAt = os.clock() else PL.all = PL.all + 1 end
    PL.dirty = PL.dirty or os.clock()
end
local function isHidden(cat, x, y)
    for _, h in ipairs(PL.hidden) do
        if h.cat == cat and not h.icon and (h.x - x) ^ 2 + (h.y - y) ^ 2 < 900 then return true end
    end
end

-- место, увиденное на сервере. Уже известное уточняет своё положение, новое добавляется в список
function PL.learn(cat, name, x, y, z, named)
    local c = PL.cat[cat]
    if not c or cat == 'mine' or isHidden(cat, x, y) then return nil end
    local best, bestD
    for _, p in ipairs(PL.list) do
        if p.cat == cat then
            local d = math.sqrt((p.x - x) ^ 2 + (p.y - y) ^ 2)
            local r = (p.src == 'base' and not p.fixed) and math.max(40, c.radius) or c.radius
            if d < r and (not best or d < bestD) then best, bestD = p, d end
        end
    end
    if best then
        if named then best.name, best.named = name, true end
        if best.src == 'base' and not best.fixed then
            best.fixed = true
            if bestD > 3 then best.x, best.y, best.z, best.moved = x, y, z, true; changed(cat) end
        elseif best.src == 'new' and not best.named and name ~= c.one and name ~= best.name and (best.name == c.one or bestD < 2) then
            best.name = name; changed(cat)
        end
        return best
    end
    local p = make(cat, name, x, y, z, 'new')
    p.named = named
    PL.list[#PL.list + 1] = p
    changed(cat)
    return p
end

-- вид, которого нет в общем списке: раздел меню этого сервера
local DYN = { { 90, 140, 200 }, { 200, 120, 90 }, { 110, 160, 90 }, { 170, 110, 190 }, { 90, 165, 160 }, { 190, 150, 70 } }
function PL.addCat(title)
    title = cut(title, 22)
    local low, h = lower(title), 7
    for _, c in ipairs(PL.cats) do if lower(c[2]) == low and c[1] ~= 'mine' then return c[1] end end
    for i = 1, #low do h = (h * 31 + low:byte(i)) % 1000003 end
    local id = 'g' .. h
    if not PL.cat[id] then
        local rgb = DYN[h % #DYN + 1]
        table.insert(PL.cats, #PL.cats, { id, title, 'brief', rgb, 20, title })
        PL.cat[id] = { id = id, title = title, glyph = 'brief', rgb = rgb, radius = 20, one = title, dyn = true }
        changed()
    end
    return id
end
-- место, собранное раньше из меню сервера: точка известна точно
function PL.addGps(cat, name, x, y, z, named)
    local c = PL.cat[cat]
    if not c or isHidden(cat, x, y) then return nil end
    local best, bestD
    for i, p in ipairs(PL.list) do
        if p.cat == cat and p.src ~= 'mine' then
            local d = math.sqrt((p.x - x) ^ 2 + (p.y - y) ^ 2)
            if p.gps then
                if d < 12 then return p end
            else
                local r = p.src == 'base' and math.max(40, c.radius) or c.radius
                if d < r and (not best or d < bestD) then best, bestD = i, d end
            end
        end
    end
    local old = best and table.remove(PL.list, best)
    local p = make(cat, old and old.named and old.name or name, x, y, z, 'new')
    p.gps, p.named = true, named or old and old.named or nil
    PL.list[#PL.list + 1] = p
    if old and PL.sel == old then PL.sel = p end
    changed(cat)
    return p
end
PL.dir = DIR

local function rows(path)
    local f = io.open(path, 'r')
    local t = {}
    if not f then return t, false end
    for line in f:lines() do
        line = line:gsub('^\239\187\191', ''):gsub('\r$', '')
        if line ~= '' and line:sub(1, 1) ~= '#' then
            local r = {}
            for v in (line .. '\t'):gmatch('(.-)\t') do r[#r + 1] = v end
            t[#t + 1] = r
        end
    end
    f:close()
    return t, true
end

function PL.save()
    PL.dirty = nil
    if not PL.key then return false end
    local out = { '# свои метки, места, найденные на сервере, и скрытые места', 'ver\t3' }
    if PL.full then out[#out + 1] = 'full' end   -- здесь полный список сервера, файл из архива не читается
    local used = {}
    for _, p in ipairs(PL.list) do used[p.cat] = true end
    for _, h in ipairs(PL.hidden) do used[h.cat] = true end
    for _, c in ipairs(PL.cats) do if PL.cat[c[1]].dyn and used[c[1]] then out[#out + 1] = 'cat\t' .. c[1] .. '\t' .. c[2] end end
    for _, p in ipairs(PL.list) do
        if p.src == 'mine' then
            out[#out + 1] = table.concat({ 'mine', p.icon, p.color, p.name, string.format('%.1f\t%.1f', p.x, p.y) }, '\t')
        elseif p.src == 'new' or p.moved or p.named then
            out[#out + 1] = table.concat({ 'new', p.cat, p.name, string.format('%.1f\t%.1f\t%.1f', p.x, p.y, p.z or 0), (p.named and 'named' or '') .. (p.gps and 'gps' or '') }, '\t')
        end
    end
    for _, h in ipairs(PL.gone) do out[#out + 1] = string.format('gone\t%s\t%.1f\t%.1f', h.cat, h.x, h.y) end
    for _, h in ipairs(PL.hidden) do out[#out + 1] = string.format('hide\t%s\t%.1f\t%.1f%s', h.cat, h.x, h.y, h.icon and '\ticon' or '') end
    for _, a in ipairs(PL.names) do out[#out + 1] = string.format('name\t%s\t%.1f\t%.1f', a.name, a.x, a.y) end
    if createDirectory and not (doesDirectoryExist and doesDirectoryExist(DIR)) then pcall(createDirectory, DIR) end
    local f = io.open(DIR .. PL.key .. '_user.txt', 'w')
    if not f then return false end
    f:write(table.concat(out, '\n'), '\n')
    f:close()
    return true
end

function PL.style(p)
    p.icon = math.max(1, math.min(#PL.mineIcons, math.floor(tonumber(p.icon) or 1)))
    p.color = math.max(1, math.min(#PL.mineColors, math.floor(tonumber(p.color) or 1)))
    p.glyph, p.rgb = PL.mineIcons[p.icon], PL.mineColors[p.color]
end

function PL.load(key, title)
    if PL.dirty then PL.save() end
    PL.key, PL.title = key, title or ''
    PL.list, PL.hidden, PL.gone, PL.sel, PL.dirty = {}, {}, {}, nil, nil
    for i = #PL.cats, 1, -1 do   -- виды другого сервера
        local id = PL.cats[i][1]
        if PL.cat[id].dyn then table.remove(PL.cats, i); PL.cat[id] = nil; if PL.kind == id then PL.kind = nil end end
    end
    local user = rows(DIR .. key .. '_user.txt')
    PL.names = {}
    for i = #user, 1, -1 do   -- личное имущество местом не считается
        local r = user[i]
        if r[1] == 'cat' and lower(r[3] or ''):find('имуществ', 1, true) then
            for k = #user, 1, -1 do if user[k][1] == 'new' and user[k][2] == r[2] then user[k] = { '' } end end
            user[i] = { '' }
        end
    end
    PL.cat.graf.title = key == 'evolve' and 'Граффити' or 'Покраска'
    PL.cat.graf.one = PL.cat.graf.title
    local old, first, hasGps = #user > 0, #user > 0, false
    for _, r in ipairs(user) do
        if r[1] == 'ver' then first = false; if (tonumber(r[2]) or 0) >= 3 then old = false end end
        if r[1] == 'full' or old and r[1] == 'new' and (r[7] or ''):find('gps', 1, true) then hasGps = true end
    end
    PL.full = hasGps
    for _, r in ipairs(user) do if r[1] == 'cat' and r[3] then PL.addCat(r[3]) end end
    if key == 'evolve' and first then   -- раньше граффити по ошибке записывались как автосервисы
        for _, r in ipairs(user) do
            if r[1] == 'new' and r[2] == 'sto' and r[3] == 'Автосервис' then r[2], r[3] = 'graf', 'Граффити'
            elseif r[1] == 'hide' and r[2] == 'sto' then r[2] = 'graf' end
        end
    end
    for _, r in ipairs(user) do
        local x, y = tonumber(r[3]), tonumber(r[4])
        if r[1] == 'hide' and PL.cat[r[2]] and x and y then PL.hidden[#PL.hidden + 1] = { cat = r[2], x = x, y = y, icon = r[5] == 'icon' } end
        if r[1] == 'name' and x and y then PL.names[#PL.names + 1] = { name = r[2], x = x, y = y } end
        if r[1] == 'gone' and PL.cat[r[2]] and x and y then PL.gone[#PL.gone + 1] = { cat = r[2], x = x, y = y } end
    end
    local function isGone(cat, x, y)
        for _, h in ipairs(PL.gone) do if h.cat == cat and math.abs(h.x - x) < 1 and math.abs(h.y - y) < 1 then return true end end
    end
    local n, renumbered = 0, false
    -- собранное на самом сервере полнее и новее списка из архива
    for _, r in ipairs(hasGps and {} or rows(DIR .. key .. '.txt')) do
        if r[1] == 'cat' and r[3] then PL.addCat(r[3]) end
        local x, y = tonumber(r[3]), tonumber(r[4])
        if PL.cat[r[1]] and r[1] ~= 'mine' and x and y and not isHidden(r[1], x, y) and not isGone(r[1], x, y) then
            local p = make(r[1], r[2], x, y, nil, 'base')
            p.x0, p.y0 = x, y
            PL.list[#PL.list + 1] = p
            n = n + 1
        end
    end
    for _, r in ipairs(user) do
        if r[1] == 'mine' then
            local x, y = tonumber(r[5]), tonumber(r[6])
            if x and y then
                local p = make('mine', r[4], x, y, nil, 'mine')
                p.icon, p.color = r[2], r[3]
                PL.style(p)
                PL.list[#PL.list + 1] = p
            end
        elseif r[1] == 'new' then
            local x, y, z = tonumber(r[4]), tonumber(r[5]), tonumber(r[6])
            local fl = r[7] or ''
            local named = fl:find('named', 1, true) and true or nil
            if not named then
                local t = PL.noNumber(r[3])
                if t ~= r[3] then r[3], renumbered = t, true end
            end
            if x and y and fl:find('gps', 1, true) then PL.addGps(r[2], r[3], x, y, z, named)
            elseif x and y then PL.learn(r[2], r[3], x, y, z ~= 0 and z or nil, named) end
        end
    end
    PL.all = PL.all + 1
    PL.ver, PL.dirty = PL.ver + 1, (old or renumbered) and os.clock() or nil
    print(string.format('[SA 3D Map] places: %s, %d from the list, %d total, %d hidden', key, n, #PL.list, #PL.hidden))
end

function PL.addMine(x, y)
    if not PL.key then PL.key, PL.title = 'offline', 'Без сервера' end
    local n = 1
    for _, p in ipairs(PL.list) do if p.src == 'mine' then n = n + 1 end end
    local p = make('mine', 'Метка ' .. n, x, y, nil, 'mine')
    p.icon, p.color = 1, 1
    PL.style(p)
    PL.list[#PL.list + 1] = p
    changed()
    return p
end
-- удалить: место вернётся, когда скрипт снова увидит его на сервере. hide: не показывать больше
function PL.remove(p, hide)
    if p.live then   -- значок сервера: он приходит снова и снова, поэтому запоминается как скрытый
        PL.hidden[#PL.hidden + 1] = { cat = p.cat, x = p.x, y = p.y, icon = true }
        changed()
        return
    end
    for i, q in ipairs(PL.list) do if q == p then table.remove(PL.list, i); break end end
    if p.src == 'base' and not hide then PL.gone[#PL.gone + 1] = { cat = p.cat, x = p.x0, y = p.y0 } end
    if p.src ~= 'mine' and hide then PL.hidden[#PL.hidden + 1] = { cat = p.cat, x = p.x, y = p.y } end
    changed()
end
function PL.unhide()
    PL.hidden, PL.gone, PL.full = {}, {}, false   -- список сервера из архива читается заново
    PL.save()
    if PL.key then PL.load(PL.key, PL.title) end
end
PL.touch = changed
-- название от пользователя; пустое возвращает прежнее
function PL.rename(p, name)
    if p.live then
        for i = #PL.names, 1, -1 do
            local a = PL.names[i]
            if math.abs(a.x - p.x) < 1 and math.abs(a.y - p.y) < 1 then table.remove(PL.names, i) end
        end
        if name ~= '' and name ~= p.own then PL.names[#PL.names + 1] = { name = name, x = p.x, y = p.y } end
        p.name = name ~= '' and name or p.own
    else
        p.own = p.own or p.name
        p.name = name ~= '' and name or PL.cat[p.cat].one
        if p.src ~= 'mine' then p.named = name ~= '' or nil end
    end
    PL.dirty = os.clock()
end

-- вид спрятан на карте. Для вида, спрятанного на сервере изначально, запись означает обратное
local function hideKey(cat)
    local def = HIDE_AT[PL.key] and HIDE_AT[PL.key][cat]
    return def and (cat .. '_' .. PL.key) or cat, def or false
end
function PL.hides(cat)
    local key, def = hideKey(cat)
    return ((',' .. settings.hideCats .. ','):find(',' .. key .. ',', 1, true) ~= nil) ~= def
end
function PL.toggleCat(cat)
    local key = hideKey(cat)
    local t, was = {}, false
    for v in settings.hideCats:gmatch('[%w_]+') do if v == key then was = true else t[#t + 1] = v end end
    if not was then t[#t + 1] = key end
    settings.hideCats = table.concat(t, ',')
    PL.ver, PL.all = PL.ver + 1, PL.all + 1
end

-- значок сервера: убран пользователем или на этом месте уже есть запомненное место того же вида
local function checkIcon(b)
    b.own = PL.cat[b.cat].one
    b.name, b.drop = b.own, false
    for _, a in ipairs(PL.names) do
        if math.abs(a.x - b.x) < 1 and math.abs(a.y - b.y) < 1 then b.name = a.name end
    end
    for _, h in ipairs(PL.hidden) do
        local r = h.icon and 4 or 900
        if h.cat == b.cat and (h.x - b.x) ^ 2 + (h.y - b.y) ^ 2 < r then b.drop = true; return end
    end
    if settings.places then
        local r = math.max(3, PL.cat[b.cat].radius) ^ 2
        for _, p in ipairs(PL.list) do
            if p.cat == b.cat and (p.x - b.x) ^ 2 + (p.y - b.y) ^ 2 < r then b.drop = true; return end
        end
    end
end

-- значки сервера и места. px, py, range - только рядом (для радара)
function PL.merge(list, px, py, range)
    if not px then PL.hits = nil end   -- значки для щелчков карта запишет заново; когда все скрыты, их нет
    local fresh = next(PL.recheck) and PL.recheck or nil
    if PL.hideVer ~= PL.all or PL.hideSet ~= settings.hideCats or PL.hidePlaces ~= settings.places then
        PL.hideVer, PL.hideSet, PL.hidePlaces = PL.all, settings.hideCats, settings.places
        PL.check = (PL.check or 0) + 1
        PL.hide = {}
        for _, c in ipairs(PL.cats) do PL.hide[c[1]] = PL.hides(c[1]) end
    end
    local out, n, live, sig = {}, 0, {}, 0
    for _, b in ipairs(list) do
        if not b.live then n = n + 1; out[n] = b
        else
            if b.check ~= PL.check or fresh and fresh[b.cat] or b.cx ~= b.x or b.cy ~= b.y then
                b.check, b.cx, b.cy = PL.check, b.x, b.y
                checkIcon(b)
            end
            if not b.drop then
                live[#live + 1] = b
                sig = sig + b.slot * 131 + b.sprite * 17 + math.floor(b.x) + math.floor(b.y) * 3
                if not PL.hide[b.cat] then n = n + 1; out[n] = b end
            end
        end
    end
    if fresh then PL.recheck = {} end
    if not px then
        PL.live = live
        sig = sig + #live * 1000003
        if sig ~= PL.liveSig then PL.liveSig, PL.liveVer = sig, PL.liveVer + 1 end
    end
    if px and not settings.placesRadar or not settings.places then return out end
    for _, p in ipairs(PL.list) do
        if not PL.hide[p.cat] and (not px or (math.abs(p.x - px) < range and math.abs(p.y - py) < range)) then
            n = n + 1
            out[n] = p
        end
    end
    return out
end
-- точное время частей скрипта, мс
pcall(ffi.cdef, 'int __stdcall QueryPerformanceCounter(int64_t*); int __stdcall QueryPerformanceFrequency(int64_t*);')
local tick0, freq = ffi.new('int64_t[1]'), ffi.new('int64_t[1]')
ffi.C.QueryPerformanceFrequency(freq)
local function ms() ffi.C.QueryPerformanceCounter(tick0); return tonumber(tick0[0]) / tonumber(freq[0]) * 1000 end
PL.cost = {}
function PL.timed(name, fn)
    return function(...)
        local t = ms()
        local r = fn(...)
        PL.cost[name] = (PL.cost[name] or 0) + ms() - t
        return r
    end
end
-- файл и лог пишутся, когда открыта карта или закрывается игра, а не на ходу
function PL.flush()
    if PL.dirty then PL.save() end
    for _, n in ipairs(PL.notes) do print('[SA 3D Map] ' .. n) end
    PL.notes = {}
end
addEventHandler('onScriptTerminate', function(scr)
    if scr == script.this then pcall(PL.flush) end
end)

local nextServer, lastTick = 0, nil
function PL.tick(now)
    if PL.dirty and now - PL.dirty > 120 then PL.save() end
    -- долгие кадры: в лог, сколько из них заняла карта (не чаще раза в 3 секунды)
    local dt = lastTick and now - lastTick or 0
    lastTick = now
    local c = PL.cost
    if dt > 0.035 and dt < 1 and now >= (PL.nextSlow or 0) and #PL.notes < 60 then
        PL.nextSlow = now + 3
        PL.notes[#PL.notes + 1] = string.format('slow frame %.0f ms: radar list %.1f, radar icons %.1f, map logic %.0f, map drawing %.0f',
            dt * 1000, c.list or 0, c.icons or 0, (data.tMain or 0) * 1000, (data.lastPresent or 0) * 1000)
    end
    c.list, c.icons = 0, 0
    if now >= nextServer then
        nextServer = now + 1
        local online = true
        if sampGetGamestate then
            local ok, gs = pcall(sampGetGamestate)
            online = ok and gs == 3
        end
        if online and sampGetCurrentServerName then
            local okN, name = pcall(sampGetCurrentServerName)
            local okA, ip, port = pcall(sampGetCurrentServerAddress)
            local key, title = PL.serverKey(okN and name, okA and ip and (tostring(ip) .. '_' .. tostring(port)))
            if key and key ~= PL.key then PL.load(key, title) end
        end
    end
end
end)()
-- цвет метки игрока = цвет его ника (клист) в SA-MP; nil - не игрок или скрыт
local function playerRGB(handle)
    if not (sampGetPlayerIdByCharHandle and sampGetPlayerColor) then return nil end
    local ok, res, id = pcall(sampGetPlayerIdByCharHandle, handle)
    if not (ok and res) then return nil end
    local okc, argb = pcall(sampGetPlayerColor, id)
    if not okc or not argb then return nil end
    return { bit.band(bit.rshift(argb, 16), 255), bit.band(bit.rshift(argb, 8), 255), bit.band(argb, 255) }
end

local function blipRGB(b)
    local v = traceColour(b.colour, bit.band(b.flags, 1), bit.band(bit.rshift(b.flags, 3), 1))
    return { bit.band(bit.rshift(v, 24), 255), bit.band(bit.rshift(v, 16), 255), bit.band(bit.rshift(v, 8), 255) }
end
local MAX_BLIPS = 175

-- категории: цвет, значок, название
local G_FOOD, G_GUN, G_SERV, G_SHOP, G_CAR, G_MISC = { 240, 150, 50 }, { 205, 95, 60 }, { 60, 120, 225 }, { 165, 90, 220 }, { 40, 165, 165 }, { 125, 125, 145 }
local SPRITES = {
    [31] = { { 60, 185, 90 }, 'house', 'Дом (свободен)' },
    [32] = { { 225, 70, 70 }, 'house', 'Дом (занят)' },
    [35] = { G_SERV, 'save', 'Сохранение' },
    [22] = { { 230, 70, 80 }, 'plus', 'Больница' },
    [30] = { { 50, 95, 210 }, 'star', 'Полиция' },
    [52] = { { 70, 160, 80 }, '$', 'Банк / деньги' },
    [25] = { { 200, 160, 40 }, '$', 'Казино' }, [44] = { { 200, 160, 40 }, '$', 'Казино' },
    [6] = { G_GUN, 'gun', 'Оружейный магазин' }, [18] = { G_GUN, 'gun', 'Оружие' },
    [10] = { G_FOOD, 'burger', 'Бургерная' }, [14] = { G_FOOD, 'chicken', 'Курочка' }, [29] = { G_FOOD, 'pizza', 'Пиццерия' },
    [17] = { G_FOOD, 'food', 'Закусочная' }, [50] = { G_FOOD, 'food', 'Кафе' },
    [48] = { G_SHOP, 'note', 'Клуб' }, [49] = { G_SHOP, 'cocktail', 'Бар' },
    [7] = { G_SHOP, 'scissors', 'Парикмахерская' }, [39] = { G_SHOP, 'heart', 'Тату-салон' }, [45] = { G_SHOP, 'shirt', 'Магазин одежды' },
    [54] = { G_SHOP, 'dumbbell', 'Спортзал' },
    [27] = { G_CAR, 'wrench', 'Тюнинг' }, [63] = { G_CAR, 'spray', 'Покраска' }, [55] = { G_CAR, 'lock', 'Штрафстоянка' },
    [36] = { G_SERV, 'wheel', 'Автошкола' }, [51] = { G_CAR, 'truck', 'Грузоперевозки' },
    [5] = { G_SERV, 'plane', 'Аэропорт' }, [9] = { G_CAR, 'anchor', 'Лодки' }, [20] = { { 220, 80, 50 }, 'fire', 'Пожарная часть' },
    [33] = { G_MISC, 'flag', 'Гонка' }, [53] = { { 230, 70, 80 }, 'flag', 'Флаг' }, [19] = { { 230, 70, 80 }, '!', 'Враг' },
    [37] = { G_MISC, '?', 'Метка' },
    [58] = { { 70, 110, 230 }, 'dot', 'Банда' }, [59] = { { 170, 80, 220 }, 'dot', 'Банда' }, [60] = { { 230, 200, 60 }, 'dot', 'Банда' },
    [61] = { { 140, 140, 150 }, 'dot', 'Банда' }, [62] = { { 60, 180, 80 }, 'dot', 'Банда' },
}local SKIP = { [2] = true, [3] = true, [4] = true, [41] = true, [56] = true, [57] = true }
local PALETTE = { [0] = { 200, 40, 40 }, { 70, 150, 70 }, { 60, 80, 200 }, { 230, 230, 230 }, { 235, 200, 80 }, { 170, 90, 230 }, { 60, 210, 230 }, { 220, 40, 40 }, { 235, 200, 80 } }

local function blipPos(b, kind)
    if kind == 4 or kind == 5 then return b.x, b.y, b.z end
    local h = b.entity
    local ok, x, y, z
    if kind == 1 then
        if doesVehicleExist and doesVehicleExist(h) then ok, x, y, z = pcall(getCarCoordinates, h) end
    elseif kind == 2 then
        if doesCharExist and doesCharExist(h) then ok, x, y, z = pcall(getCharCoordinates, h) end
    elseif kind == 3 then
        if doesObjectExist and doesObjectExist(h) then ok, x, y, z = pcall(getObjectCoordinates, h) end
    elseif kind == 7 then
        if doesPickupExist and doesPickupExist(h) then ok, x, y, z = pcall(getPickupCoordinates, h) end
    end
    if ok and x then return x, y, z end
    return nil
end

-- номер значка сервера -> вид в списке мест; чего нет здесь - в неизвестных
local SPRITE_CAT = { [31] = 'houseG', [32] = 'houseR', [35] = 'save', [22] = 'hospital', [30] = 'police', [52] = 'bank', [25] = 'casino', [44] = 'casino',
    [6] = 'gun', [18] = 'gun', [10] = 'food', [14] = 'food', [29] = 'food', [17] = 'food', [50] = 'food', [48] = 'bar', [49] = 'bar',
    [7] = 'barber', [39] = 'barber', [45] = 'clothes', [54] = 'gym', [27] = 'sto', [63] = 'graf', [55] = 'impound', [36] = 'school', [51] = 'truck',
    [5] = 'air', [9] = 'boat', [20] = 'fire', [33] = 'flag', [53] = 'flag', [19] = 'enemy', [58] = 'gang', [59] = 'gang', [60] = 'gang', [61] = 'gang', [62] = 'gang' }
local liveIcons = {}
-- текущие значки: { x, y, z, rgb, glyph, name }
local function readBlips()
    local list = {}
    for i = 0, MAX_BLIPS - 1 do
        local b = BLIPS[i]
        local show = bit.band(b.flags2, 3)
        if bit.band(b.flags, 2) ~= 0 and (show == 2 or show == 3) and not SKIP[b.sprite] then
            local kind = bit.band(bit.rshift(b.flags2, 2), 15)
            -- машины (личный транспорт игроков и т.п.) на карте не нужны
            local x, y, z
            if kind ~= 1 then x, y, z = blipPos(b, kind) end
            if x then
                local cat = SPRITES[b.sprite]
                local rgb, glyph, name
                if cat then
                    rgb, glyph, name = cat[1], cat[2], cat[3]
                elseif b.sprite == 0 then
                    if kind == 2 then rgb = playerRGB(b.entity) end
                    if not rgb then
                        local okc, v = pcall(blipRGB, b)
                        rgb = okc and v or PALETTE[math.min(b.colour, 8)] or G_MISC
                    end
                    -- цветная точка (значок 0): игрок рядом (привязан к персонажу) или дальний игрок,
                    -- которого SA-MP показывает точкой по координатам, - рисуются одинаково
                    glyph, name = 'player', 'Игрок'
                else
                    rgb, glyph, name = G_MISC, '?', 'Неизвестная метка'
                end
                local short = bit.band(b.flags, 4) ~= 0
                if glyph == 'player' then list[#list + 1] = { x = x, y = y, z = z, rgb = rgb, glyph = glyph, name = name, short = short }
                else
                    -- значок сервера: одна и та же таблица, пока он стоит (чтобы его можно было выбрать)
                    local it = liveIcons[i]
                    if not it or it.sprite ~= b.sprite then
                        it = { live = true, slot = i, sprite = b.sprite, cat = SPRITE_CAT[b.sprite] or 'unknown', name = name }
                        liveIcons[i] = it
                    end
                    it.x, it.y, it.z, it.rgb, it.glyph, it.short = x, y, z, rgb, glyph, short
                    list[#list + 1] = it
                end
            end
        end
    end
    return list
end

local P = nil   -- ImVec2[16] для многоугольников
local function poly(dl, n, col) lib.ImDrawList_AddConvexPolyFilled(dl, P, n, col) end

-- Рисовальщик значков: одни и те же значки рисуются на карте (ImGui) и на радаре (Direct3D)
local gDL
local imPainter = {
    tri = function(x0, y0, x1, y1, x2, y2, col)
        A.x, A.y, B.x, B.y, C.x, C.y = x0, y0, x1, y1, x2, y2
        lib.ImDrawList_AddTriangleFilled(gDL, A, B, C, col)
    end,
    rect = function(x0, y0, x1, y1, col, rnd)
        A.x, A.y, B.x, B.y = x0, y0, x1, y1
        lib.ImDrawList_AddRectFilled(gDL, A, B, col, rnd or 0, rnd and 15 or 0)
    end,
    circ = function(x, y, r, col, seg)
        A.x, A.y = x, y
        lib.ImDrawList_AddCircleFilled(gDL, A, r, col, seg or 16)
    end,
    line = function(x0, y0, x1, y1, col, w)
        A.x, A.y, B.x, B.y = x0, y0, x1, y1
        lib.ImDrawList_AddLine(gDL, A, B, col, w)
    end,
    poly = function(pts, n, col)
        for i = 0, n - 1 do P[i].x, P[i].y = pts[i * 2 + 1], pts[i * 2 + 2] end
        lib.ImDrawList_AddConvexPolyFilled(gDL, P, n, col)
    end,
}

local litePainter = setmetatable({ circ = function(x, y, r, col, seg)
    A.x, A.y = x, y
    lib.ImDrawList_AddCircleFilled(gDL, A, r, col, math.min(8, seg or 8))
end }, { __index = imPainter })

-- Значки рисуются примитивами в нормированных координатах (-1..1, y вниз) внутри кружка.
-- fg - белый, bg - цвет кружка (для вырезов)
local gP, gX, gY, gK, gFG, gBG
local function gc(c) return c == 'bg' and gBG or gFG end
local function R(x0, y0, x1, y1, c, rnd)
    gP.rect(gX + x0 * gK, gY + y0 * gK, gX + x1 * gK, gY + y1 * gK, gc(c), rnd and rnd * gK)
end
local function T(x0, y0, x1, y1, x2, y2, c)
    gP.tri(gX + x0 * gK, gY + y0 * gK, gX + x1 * gK, gY + y1 * gK, gX + x2 * gK, gY + y2 * gK, gc(c))
end
local function O(x, y, rad, c)
    gP.circ(gX + x * gK, gY + y * gK, rad * gK, gc(c), 16)
end
local function L(pts, w, c)
    for i = 1, #pts - 2, 2 do
        gP.line(gX + pts[i] * gK, gY + pts[i + 1] * gK, gX + pts[i + 2] * gK, gY + pts[i + 3] * gK, gc(c), w * gK)
        if i > 1 then gP.circ(gX + pts[i] * gK, gY + pts[i + 1] * gK, w * gK * 0.5, gc(c), 8) end   -- стык
    end
end
local qBuf = {}
local function Q(pts, c)
    local n = #pts / 2
    for i = 1, #pts, 2 do qBuf[i], qBuf[i + 1] = gX + pts[i] * gK, gY + pts[i + 1] * gK end
    gP.poly(qBuf, n, gc(c))
end
local GLYPHS = {
    house = function()
        T(0, -1, 1, 0, -1, 0); R(-0.65, -0.05, 0.65, 0.8); R(-0.18, 0.3, 0.18, 0.8, 'bg')
    end,
    save = function()   -- дискета
        R(-0.8, -0.8, 0.8, 0.8, nil, 0.12); R(-0.42, -0.8, 0.42, -0.28, 'bg'); R(0.12, -0.72, 0.3, -0.36)
        R(-0.55, 0.12, 0.55, 0.8, 'bg'); R(-0.38, 0.3, 0.38, 0.38); R(-0.38, 0.5, 0.38, 0.58)
    end,
    plus = function() R(-0.85, -0.27, 0.85, 0.27); R(-0.27, -0.85, 0.27, 0.27 + 0.58) end,
    star = function()
        for k = 0, 4 do
            local a0 = -math.pi / 2 + k * 2 * math.pi / 5
            Q({ 0, 0, math.cos(a0 - math.pi / 5) * 0.42, math.sin(a0 - math.pi / 5) * 0.42, math.cos(a0) * 1.0, math.sin(a0) * 1.0,
                math.cos(a0 + math.pi / 5) * 0.42, math.sin(a0 + math.pi / 5) * 0.42 })
        end
    end,
    pizza = function()   -- кусок пиццы
        R(-0.9, -0.85, 0.9, -0.5, nil, 0.15); T(-0.8, -0.55, 0.8, -0.55, 0, 0.95)
        O(-0.28, -0.22, 0.15, 'bg'); O(0.28, -0.2, 0.14, 'bg'); O(0.02, 0.3, 0.13, 'bg')
    end,
    burger = function()
        Q({ -0.85, -0.2, -0.75, -0.55, -0.45, -0.8, 0, -0.88, 0.45, -0.8, 0.75, -0.55, 0.85, -0.2 })
        R(-0.92, -0.05, 0.92, 0.2, nil, 0.1); R(-0.85, 0.35, 0.85, 0.72, nil, 0.18)
    end,
    chicken = function()   -- куриная ножка
        O(-0.22, -0.22, 0.6); L({ 0.1, 0.1, 0.62, 0.62 }, 0.26); O(0.78, 0.6, 0.17); O(0.6, 0.78, 0.17)
    end,
    food = function()   -- вилка и нож
        L({ -0.4, -0.25, -0.4, 0.9 }, 0.2); R(-0.68, -0.4, -0.12, -0.2, nil, 0.08)
        L({ -0.64, -0.9, -0.64, -0.3 }, 0.1); L({ -0.4, -0.9, -0.4, -0.3 }, 0.1); L({ -0.16, -0.9, -0.16, -0.3 }, 0.1)
        Q({ 0.3, -0.9, 0.55, -0.75, 0.55, 0.15, 0.3, 0.15 }); L({ 0.42, 0.1, 0.42, 0.9 }, 0.2)
    end,
    cocktail = function()   -- бокал мартини
        T(-0.85, -0.75, 0.85, -0.75, 0, 0.1); L({ 0, 0.05, 0, 0.72 }, 0.14); R(-0.45, 0.68, 0.45, 0.84, nil, 0.06)
        O(0.18, -0.45, 0.13, 'bg'); L({ 0.18, -0.45, 0.55, -0.95 }, 0.08)
    end,
    note = function()   -- нота
        O(-0.28, 0.52, 0.32); L({ 0.02, 0.55, 0.02, -0.8 }, 0.17); Q({ 0.02, -0.88, 0.62, -0.55, 0.62, -0.3, 0.02, -0.6 })
    end,
    gun = function()   -- пистолет стволом влево
        R(-0.92, -0.5, 0.8, -0.12, nil, 0.06); Q({ 0.22, -0.15, 0.76, -0.15, 0.62, 0.78, 0.12, 0.78 })
        L({ -0.05, -0.12, -0.05, 0.25, 0.2, 0.25 }, 0.1)
    end,
    scissors = function()
        L({ -0.3, 0.32, 0.55, -0.9 }, 0.18); L({ 0.3, 0.32, -0.55, -0.9 }, 0.18)
        O(-0.42, 0.55, 0.32); O(-0.42, 0.55, 0.15, 'bg'); O(0.42, 0.55, 0.32); O(0.42, 0.55, 0.15, 'bg')
    end,
    heart = function() O(-0.38, -0.25, 0.42); O(0.38, -0.25, 0.42); T(-0.78, -0.12, 0.78, -0.12, 0, 0.8) end,
    shirt = function()
        R(-0.48, -0.6, 0.48, 0.85, nil, 0.06)
        Q({ -0.48, -0.62, -0.15, -0.75, -0.48, -0.2, -0.95, -0.25 }); Q({ 0.48, -0.62, 0.95, -0.25, 0.48, -0.2, 0.15, -0.75 })
        Q({ -0.48, -0.65, -0.95, -0.3, -0.72, 0.05, -0.48, -0.15 }); Q({ 0.48, -0.65, 0.48, -0.15, 0.72, 0.05, 0.95, -0.3 })
        T(-0.18, -0.65, 0.18, -0.65, 0, -0.38, 'bg')
    end,
    dumbbell = function()
        L({ -0.6, 0, 0.6, 0 }, 0.2); R(-0.78, -0.5, -0.5, 0.5, nil, 0.06); R(0.5, -0.5, 0.78, 0.5, nil, 0.06)
        R(-0.95, -0.28, -0.78, 0.28); R(0.78, -0.28, 0.95, 0.28)
    end,
    wrench = function()
        L({ -0.62, 0.62, 0.25, -0.25 }, 0.3); O(0.4, -0.4, 0.42); O(0.62, -0.62, 0.22, 'bg'); O(-0.62, 0.62, 0.15)
    end,
    spray = function()
        R(-0.38, -0.3, 0.38, 0.88, nil, 0.1); R(-0.2, -0.6, 0.2, -0.3); R(-0.38, 0.05, 0.38, 0.25, 'bg')
        O(0.45, -0.8, 0.09); O(0.68, -0.6, 0.09); O(0.72, -0.9, 0.08); O(0.88, -0.72, 0.07)
    end,
    lock = function()
        O(0, -0.3, 0.52); O(0, -0.3, 0.3, 'bg'); R(-0.65, -0.18, 0.65, 0.82, nil, 0.1); O(0, 0.22, 0.14, 'bg'); R(-0.05, 0.25, 0.05, 0.5, 'bg')
    end,
    wheel = function()   -- руль
        O(0, 0, 0.92); O(0, 0, 0.66, 'bg'); O(0, 0.05, 0.24); L({ -0.75, -0.05, 0.75, -0.05 }, 0.18); L({ 0, 0.05, 0, 0.8 }, 0.18)
    end,
    truck = function()
        R(-0.92, -0.6, 0.22, 0.35, nil, 0.05); Q({ 0.28, -0.3, 0.62, -0.3, 0.92, 0.05, 0.92, 0.35, 0.28, 0.35 })
        R(0.42, -0.2, 0.6, 0.02, 'bg'); O(-0.55, 0.52, 0.22); O(0.55, 0.52, 0.22)
    end,
    plane = function()
        L({ 0, -0.88, 0, 0.82 }, 0.24); T(-0.95, 0.2, 0.95, 0.2, 0, -0.32); T(-0.42, 0.88, 0.42, 0.88, 0, 0.52)
    end,
    anchor = function()
        O(0, -0.68, 0.2); O(0, -0.68, 0.09, 'bg'); L({ 0, -0.5, 0, 0.8 }, 0.17); L({ -0.38, -0.28, 0.38, -0.28 }, 0.15)
        L({ -0.75, 0.22, -0.48, 0.62, 0, 0.82, 0.48, 0.62, 0.75, 0.22 }, 0.15)
        T(-0.9, 0.3, -0.6, 0.3, -0.75, 0.05); T(0.6, 0.3, 0.9, 0.3, 0.75, 0.05)
    end,
    fire = function()
        O(0, 0.28, 0.58); T(-0.55, 0.1, 0.55, 0.1, 0.12, -0.95); T(-0.5, 0.05, -0.1, 0.05, -0.45, -0.45)
        O(0.02, 0.42, 0.25, 'bg')
    end,
    flag = function()
        L({ -0.58, -0.9, -0.58, 0.9 }, 0.15); T(-0.52, -0.9, 0.82, -0.48, -0.52, -0.05)
    end,
    ['!'] = function() R(-0.15, -0.85, 0.15, 0.3, nil, 0.08); O(0, 0.62, 0.17) end,
    cart = function()   -- тележка
        L({ -0.95, -0.7, -0.62, -0.7, -0.32, 0.32, 0.65, 0.32 }, 0.16); Q({ -0.52, -0.45, 0.92, -0.45, 0.68, 0.12, -0.36, 0.12 })
        O(-0.2, 0.7, 0.18); O(0.52, 0.7, 0.18)
    end,
    pump = function()   -- колонка
        R(-0.72, -0.85, 0.2, 0.85, nil, 0.1); R(-0.52, -0.62, 0, -0.15, 'bg')
        L({ 0.2, 0.05, 0.5, 0.05, 0.5, 0.6, 0.8, 0.6, 0.8, -0.35, 0.45, -0.7 }, 0.14)
    end,
    bed = function()
        R(-0.95, -0.62, -0.75, 0.68); R(-0.95, 0.12, 0.95, 0.42); R(0.75, 0.12, 0.95, 0.68)
        O(-0.45, -0.14, 0.22); R(-0.16, -0.3, 0.94, 0.12, nil, 0.12)
    end,
    car = function()
        Q({ -0.62, -0.08, -0.4, -0.6, 0.4, -0.6, 0.62, -0.08 }); R(-0.92, -0.14, 0.92, 0.4, nil, 0.14)
        O(-0.5, 0.45, 0.25); O(0.5, 0.45, 0.25); O(-0.5, 0.45, 0.11, 'bg'); O(0.5, 0.45, 0.11, 'bg')
        Q({ -0.38, -0.12, -0.27, -0.44, 0.27, -0.44, 0.38, -0.12 }, 'bg')
    end,
    bag = function()
        R(-0.72, -0.3, 0.72, 0.85, nil, 0.1); L({ -0.35, -0.25, -0.35, -0.68, 0.35, -0.68, 0.35, -0.25 }, 0.16)
    end,
    brief = function()   -- портфель
        R(-0.92, -0.4, 0.92, 0.72, nil, 0.12); L({ -0.35, -0.4, -0.35, -0.74, 0.35, -0.74, 0.35, -0.4 }, 0.17); R(-0.92, 0.08, 0.92, 0.2, 'bg')
    end,
    dot = function() O(0, 0, 0.5) end,
    ['$'] = function()
        L({ 0.55, -0.52, 0.3, -0.68, -0.3, -0.68, -0.55, -0.42, -0.38, -0.1, 0.38, 0.1, 0.55, 0.42, 0.3, 0.68, -0.3, 0.68, -0.55, 0.52 }, 0.2)
        L({ 0, -0.95, 0, 0.95 }, 0.15)
    end,
    ['?'] = function()
        L({ -0.48, -0.42, -0.3, -0.75, 0.15, -0.85, 0.5, -0.6, 0.45, -0.25, 0.02, 0.02, 0.02, 0.32 }, 0.22)
        O(0.02, 0.68, 0.16)
    end,
}

local function glyphDraw(painter, g, cx, cy, r, col, bg)
    local fn = GLYPHS[g]
    if not fn then return end
    gP, gX, gY, gK, gFG, gBG = painter, cx, cy, r * 0.6, col, bg
    fn()
end

-- для радара: рисуется ImGui (как на карте) поверх кадра
radarIcons.glyph = glyphDraw
function radarIcons.draw(dl, g, x, y, r, col, bg)
    if P == nil then P = ffi.new('ImVec2[16]') end
    gDL = dl
    glyphDraw(imPainter, g, x, y, r, col, bg)
end
-- неподвижные значки сервера понятного вида: по ним запоминаются места
local SPRITE_PLACE = { [22] = 'hospital', [30] = 'police', [20] = 'fire', [25] = 'casino', [44] = 'casino', [6] = 'gun', [18] = 'gun',
    [10] = 'food', [14] = 'food', [29] = 'food', [17] = 'food', [50] = 'food', [48] = 'bar', [49] = 'bar', [7] = 'barber', [39] = 'barber',
    [45] = 'clothes', [54] = 'gym', [27] = 'sto', [63] = 'graf', [36] = 'school' }
radarIcons.raw = readBlips
function radarIcons.fixed()
    local t = {}
    for i = 0, MAX_BLIPS - 1 do
        local b = BLIPS[i]
        local cat, kind = SPRITE_PLACE[b.sprite], bit.band(bit.rshift(b.flags2, 2), 15)
        if cat and bit.band(b.flags, 2) ~= 0 and (kind == 4 or kind == 5) then t[#t + 1] = { cat = cat, x = b.x, y = b.y, z = b.z } end
    end
    return t
end
-- Horizontal distance in world metres, independent of radar zoom and rotation.
function radarIcons.distance(dl,x,y,k,round,wx,wy,px,py)
    if not (wx and wy and px and py) or dl._VtxCurrentIdx>62000 then return end
    local dx,dy=wx-px,wy-py
    local meters=math.sqrt(dx*dx+dy*dy)
    if not (meters>=0 and meters<1000000) then return end
    local label=string.format('%d м',math.floor(meters+.5))
    if fonts.body then imgui.PushFont(fonts.body) end
    local size=imgui.CalcTextSize(label)
    local w,h=size.x+16*k,size.y+6*k
    if round then x=x-w*.5; y=y-h-10*k end
    x,y=math.floor(x+.5),math.floor(y+.5)
    A.x,A.y,B.x,B.y=x,y,x+w,y+h
    lib.ImDrawList_AddRectFilled(dl,A,B,U32(13,21,33,190),h*.5,15)
    A.x,A.y=math.floor(x+8*k+.5),math.floor(y+3*k+.5)
    lib.ImDrawList_AddText(dl,A,C_WHITE,label,nil)
    if fonts.body then imgui.PopFont() end
end

function radarIcons.wide(dl,fr)
    local sh=radar.shot
    if not radar.ready or gpu.lost or radarT.rtTex==nil or sh.wide~=settings.wide then return false end
    local io=imgui.GetIO()
    local size=settings.radarSize
    local base=math.max(.65,io.DisplaySize.y/1080)
    local k=base*clamp(size,.8,1)
    -- место прежнее: растёт вверх и вправо от нижнего левого угла
    local round=not settings.wide
    local h0=round and fr.ry*2 or math.max(205*base,fr.ry*2.35)
    local ratio=round and 1 or 1.76
    local h=math.min(h0*size,io.DisplaySize.y*.7,io.DisplaySize.x*.6/ratio)
    local w=h*ratio
    local x=round and fr.cx-fr.ry or math.max(6*base,fr.cx-fr.rx*1.22)
    local y=math.min(fr.cy+h0*.5,io.DisplaySize.y-6*base)-h
    data.radarPixels=w>560 and 1024 or gpu.expand and w<=280 and 256 or nil
    local cx,cy=x+w/2,y+h/2
    local corner=round and h/2 or 16*k
    local uv=round and .5 or 0.5/1.76
    local function rect(dx)
        A.x,A.y,B.x,B.y=x-dx,y-dx,x+w+dx,y+h+dx
    end
    rect(2*k)
    lib.ImDrawList_AddRectFilled(dl,A,B,U32(17,22,30,225),corner+2*k,15)
    rect(0)
    local a,b=imgui.ImVec2(0,.5-uv),imgui.ImVec2(1,.5+uv)
    lib.ImDrawList_AddImageRounded(dl,ffi.cast('void*',radarT.rtTex),A,B,a,b,C_WHITE,corner,15)
    lib.ImDrawList_AddRectFilled(dl,A,B,U32(201,215,224,math.floor(42-30*data.light/32)),corner,15)
    local function project(wx,wy)
        local u,v=worldToRadar(wx,wy,sh.c,sh.s,sh.range,sh.x,sh.y)
        return u*h*.5,-v*h*.5
    end
    local function edge(dx,dy,pad)
        local d
        if round then d=math.max(math.sqrt(dx*dx+dy*dy)/(h/2-pad),1)
        else d=math.max(math.abs(dx)/(w/2-pad),math.abs(dy)/(h/2-pad),1) end
        return cx+dx/d,cy+dy/d,d
    end
    rect(0)
    lib.ImDrawList_PushClipRect(dl,A,B,true)
    local function point(p,wx,wy)
        local u,v=project(wx,wy)
        p.x,p.y=cx+u,cy+v
    end
    -- зоны уже нарисованы внутри самой картинки; здесь - только если видеокарта без трафарета
    if not sh.zoned and not round then
        local q=imgui.ImVec2(0,0)
        for _,z in data.orderedZones() do
            local u,v=project((z.x0+z.x1)/2,(z.y0+z.y1)/2)
            local reach=(z.x1-z.x0+z.y1-z.y0)*h*.25/sh.range
            if math.abs(u)<w/2+reach and math.abs(v)<h/2+reach then
                local col=(z.flash and os.clock()%1<.5) and z.flash or z
                point(A,z.x0,z.y0);point(B,z.x0,z.y1);point(C,z.x1,z.y1);point(q,z.x1,z.y0)
                lib.ImDrawList_AddQuadFilled(dl,A,B,C,q,U32(col.r,col.g,col.b,math.min(100,col.a)))
            end
        end
    end
    if route then
        local lim=h/2-2*k
        for i=route.from,math.min(route.n-1,route.from+511) do
            local u0,v0=project(route.x[i],route.y[i])
            local u1,v1=project(route.x[i+1],route.y[i+1])
            local t0,t1=0,1
            if round then
                local dx,dy=u1-u0,v1-v0
                local qa,qb=dx*dx+dy*dy,u0*dx+v0*dy
                local disc=qb*qb-qa*(u0*u0+v0*v0-lim*lim)
                if qa<1e-6 or disc<=0 then t1=0 else
                    disc=math.sqrt(disc)
                    t0,t1=math.max(0,(-qb-disc)/qa),math.min(1,(-qb+disc)/qa)
                end
            end
            if t1>t0 then
                A.x,A.y=cx+u0+(u1-u0)*t0,cy+v0+(v1-v0)*t0
                B.x,B.y=cx+u0+(u1-u0)*t1,cy+v0+(v1-v0)*t1
                lib.ImDrawList_AddLine(dl,A,B,U32(58,156,255),4*k)
            end
        end
    end
    -- значки: все, что есть; одинаковые в одной точке мира - один раз. Игроки поверх остальных
    local seen={}
    for pass=1,2 do
        for _,it in ipairs(fr.items) do
            local player=it.glyph=='player'
            if player==(pass==2) and dl._VtxCurrentIdx<49500 then
                local dx,dy=project(it.x,it.y)
                local r=(player and 4 or 9)*k
                local sx,sy,d=edge(dx,dy,12*k)
                local show=true
                if it.short then
                    -- ближние значки не прилипают к краю, а плавно уходят за него
                    sx,sy=cx+dx,cy+dy
                    if round then show=d==1 else show=math.abs(dx)<w/2+r+2*k and math.abs(dy)<h/2+r+2*k end
                end
                if show and not player then
                    local key=it.glyph..math.floor(it.x+.5)..':'..math.floor(it.y+.5)
                    show=not seen[key]
                    seen[key]=true
                end
                if show then
                    local col=U32(it.rgb[1],it.rgb[2],it.rgb[3])
                    imPainter.circ(sx,sy,r+1.6*k,0xff201b18,18)
                    imPainter.circ(sx,sy,r,col,18)
                    if not player then glyphDraw(imPainter,it.glyph,sx,sy,r,C_WHITE,col) end
                end
            end
        end
    end
    lib.ImDrawList_PopClipRect(dl)
    local nx,ny=edge(sh.s*w,-sh.c*w,11*k)
    imPainter.circ(nx,ny,10*k,0xec1c1716,22)
    local sz=imgui.CalcTextSize('N')
    A.x,A.y=nx-sz.x/2,ny-sz.y/2
    lib.ImDrawList_AddText(dl,A,C_WHITE,'N',nil)
    local wx,wy=waypointPos()
    if wx then
        local u,v=project(wx,wy)
        local sx,sy=edge(u,v,10*k)
        imPainter.circ(sx,sy,9*k,C_WHITE,20)
        imPainter.circ(sx,sy,7*k,C_MARK,20)
    end
    local px,py=playerPos()
    local mx,my=cx,cy
    if px then
        local u,v=project(px,py)
        mx,my=edge(u,v,14*k)
    end
    local ok,hd=pcall(getCharHeading,PLAYER_PED)
    local angle=math.rad(ok and hd or 0)-math.atan2(sh.s,sh.c)
    local dx,dy=-math.sin(angle),-math.cos(angle)
    imPainter.circ(mx,my,12*k,0xf3231e1b,24)
    imPainter.tri(mx+dx*10*k,my+dy*10*k,mx-(dx*6+dy*6)*k,my+(-dy*6+dx*6)*k,mx+(-dx*6+dy*6)*k,my-(dy*6+dx*6)*k,C_WHITE)
    if round then radarIcons.distance(dl,cx,y,k,true,wx,wy,px,py)
    else radarIcons.distance(dl,x+24*k,y+24*k,k,false,wx,wy,px,py) end
    return true
end
radarIcons.drawIm = function(dl, fr)
    if P == nil then P = ffi.new('ImVec2[16]') end
    gDL = dl
    if fr.items and radarIcons.wide(dl,fr) then return end
    local k = fr.k
    local white, dark = 0xFFFFFFFF, 0xEB191414
    for _, it in ipairs(fr.places) do
        if dl._VtxCurrentIdx>49000 then break end
        local r = math.max(5, 7.5 * k)
        local col = U32(it.rgb[1], it.rgb[2], it.rgb[3], 255)
        imPainter.circ(it.sx, it.sy, r + 1.4 * k, white, 20)
        imPainter.circ(it.sx, it.sy, r, col, 20)
        glyphDraw(imPainter, it.glyph, it.sx, it.sy, r, white, col)
    end
    for _, it in ipairs(fr.players) do
        if dl._VtxCurrentIdx>55000 then break end
        local r = math.max(2.5, 3.4 * k)
        imPainter.circ(it.sx, it.sy, r + 1.3 * k, dark, 14)
        imPainter.circ(it.sx, it.sy, r, U32(it.rgb[1], it.rgb[2], it.rgb[3], 255), 14)
    end
    local wx,wy=waypointPos()
    if wx and fr.cx then
        local px,py=playerPos()
        radarIcons.distance(dl,fr.cx,fr.cy-fr.ry,math.max(.65,imgui.GetIO().DisplaySize.y/1080),true,wx,wy,px,py)
    end
end
radarIcons.list = function()
    local list = readBlips()
    local px, py = playerPos()
    return data.poi.merge(list, px or 0, py or 0, 1200)
end
-- Иконки игры на радаре на время CRadar::DrawBlips помечаются "не показывать" (вместо них
-- рисуются наши), потом пометки возвращаются. Стрелку игрока и север игра рисует как обычно.
local KEEP = { [2] = true, [3] = true, [4] = true, [56] = true, [57] = true }
local hidIdx, hidVal, hidN = {}, {}, 0
radarIcons.hide = function()
    hidN = 0
    for i = 0, MAX_BLIPS - 1 do
        local b = BLIPS[i]
        local show = bit.band(b.flags2, 3)
        if bit.band(b.flags, 2) ~= 0 and (show == 2 or show == 3) and not KEEP[b.sprite] then
            hidN = hidN + 1
            hidIdx[hidN], hidVal[hidN] = i, b.flags2
            b.flags2 = bit.band(b.flags2, 0xFC)
        end
    end
end
radarIcons.restore = function()
    for k = 1, hidN do BLIPS[hidIdx[k]].flags2 = hidVal[k] end
    hidN = 0
end
radarIcons.list = data.poi.timed('list', radarIcons.list)
radarIcons.drawIm = data.poi.timed('icons', radarIcons.drawIm)
drawBlips = function(dl, p, cx0, cy0, hovered)
    if not getCharCoordinates then return end
    local list = data.poi.merge(readBlips())
    if #list == 0 then return end
    if P == nil then P = ffi.new('ImVec2[16]') end
    local s = fonts.scale
    local small = p.ppm < 0.35 or p.flat
    for _, it in ipairs(list) do
        local z = (it.z and it.z > -50 and it.z ~= 0) and it.z or groundZ(it.x, it.y)
        local sx, sy = worldToCanvas(p, it.x, it.y, z)
        it.sx, it.sy = sx + cx0, sy + cy0
    end
    table.sort(list, function(a, b) return a.sy < b.sy end)
    local hits = {}
    data.poi.hits = hits
    local shadow, white = U32(0, 0, 0, 70), U32(255, 255, 255, 255)
    for _, it in ipairs(list) do
        if dl._VtxCurrentIdx>49000 then break end
        local gx, gy = it.sx, it.sy
        -- мест может быть несколько сотен: часть буфера остаётся игрокам и значкам сервера
        local room = not it.cat or dl._VtxCurrentIdx<47000
        if room and not (it == data.poi.sel and settings.legend and settings.places) and gx>cx0-25 and gx<cx0+p.w+25 and gy>cy0-25 and gy<cy0+p.h+55 then
        local col = U32(it.rgb[1], it.rgb[2], it.rgb[3], 255)
        local cx, cy, r
        if it.glyph == 'player' then
            r = 5 * s
            cx, cy = gx, gy
            A.x, A.y = cx, cy
            lib.ImDrawList_AddCircleFilled(dl, A, r + 1.5 * s, U32(20, 20, 25, 230), 14)
            lib.ImDrawList_AddCircleFilled(dl, A, r, col, 14)
        elseif (small or it.cat and it.cat ~= 'mine' and p.ppm < 0.8) and it.glyph ~= 'dot' and dl._VtxCurrentIdx<44000 then
            -- издалека: тот же значок без ножки, попроще нарисованный (мест бывает больше трёхсот)
            r = (p.ppm < 0.35 and 6.6 or 7.6) * s
            cx, cy = gx, gy
            A.x, A.y = cx, cy
            lib.ImDrawList_AddCircleFilled(dl, A, r + 1.2 * s, white, 14)
            lib.ImDrawList_AddCircleFilled(dl, A, r, col, 14)
            gDL = dl
            glyphDraw(litePainter, it.glyph, cx, cy, r, white, col)
        elseif small or it.cat and it.cat ~= 'mine' and p.ppm < 0.8 then
            r = 4 * s
            cx, cy = gx, gy
            A.x, A.y = cx, cy
            lib.ImDrawList_AddCircleFilled(dl, A, r + 1.2 * s, white, 12)
            lib.ImDrawList_AddCircleFilled(dl, A, r, col, 12)
        else
            r = 8.5 * s
            local stem = 7 * s
            cx, cy = gx, gy - stem - r
            -- тень на земле и ножка: значок "стоит" на карте
            for k = 0, 11 do
                local a = k / 12 * 2 * math.pi
                P[k].x, P[k].y = gx + math.cos(a) * 4.5 * s, gy + math.sin(a) * 1.8 * s
            end
            poly(dl, 12, shadow)
            A.x, A.y, B.x, B.y = gx, gy, gx, cy + r
            lib.ImDrawList_AddLine(dl, A, B, white, 1.6 * s)
            A.x, A.y = cx, cy
            lib.ImDrawList_AddCircleFilled(dl, A, r + 1.6 * s, white, 20)
            lib.ImDrawList_AddCircleFilled(dl, A, r, col, 20)
            gDL = dl
            glyphDraw(imPainter, it.glyph, cx, cy, r, white, col)
        end
        if it.cat then it.hx, it.hy, it.hr = cx, cy, r; hits[#hits + 1] = it end
        end
    end
end
end)()

-- маршрут на большой карте: линия как в GTA V, от игрока до метки
local ROUTE_PTS, ROUTE_PTS_N = nil, 0
local function drawRouteMap(dl, p, cx0, cy0)
    local r = route
    if not r or r.n < 2 then return end
    local cnt = r.n - r.from + 1
    if cnt<2 then return end
    local step=math.max(1,math.ceil(cnt/1400))
    if ROUTE_PTS == nil or ROUTE_PTS_N < cnt then
        ROUTE_PTS_N = math.max(256, cnt * 2)
        ROUTE_PTS = ffi.new('ImVec2[?]', ROUTE_PTS_N)
    end
    local n = 0
    for k = r.from, r.n+step-1,step do
        local i=math.min(k,r.n)
        local sx, sy = worldToCanvas(p, r.x[i], r.y[i], r.z[i] + (i < r.n and 0.3 or 0))   -- конец - точно в острие метки
        ROUTE_PTS[n].x, ROUTE_PTS[n].y = sx + cx0, sy + cy0
        n = n + 1
    end
    -- первая точка - сам игрок
    local s = fonts.scale
    local w = math.max(3, math.min(9, p.ppm * 3.2)) * s
    lib.ImDrawList_AddPolyline(dl, ROUTE_PTS, n, U32(ROUTE_DARK[1], ROUTE_DARK[2], ROUTE_DARK[3], 220), false, w + 3 * s)
    lib.ImDrawList_AddPolyline(dl, ROUTE_PTS, n, U32(ROUTE_COLOR[1], ROUTE_COLOR[2], ROUTE_COLOR[3], 255), false, w)
end

local function niceMeters(m)
    local best = 5
    for _, v in ipairs({ 5, 10, 20, 50, 100, 200, 500, 1000, 2000 }) do if v <= m then best = v end end
    return best
end

data.places={
    {1520.8,-1830.5,"Los Santos",0.29},
    {891.6,-85.8,"Red County",0.29},
    {1933.3,1795.1,"Las Venturas",0.29},
    {-2105.7,272.1,"San Fierro",0.29},
    {-1739.0,2326.8,"Tierra Robada",0.29},
    {194.5,1795.1,"Bone County",0.29},
    {-2105.7,-2004.3,"Whetstone",0.29},
    {-584.6,-1830.5,"Flint County",0.29},
    {-2586.6,-1652.7,"Mount Chiliad",0.29},
    {-744.4,-2248.6,"Back o Beyond",0.29},
    {-1523.7,-2207.7,"Shady Creeks",0.29},
    {-633.8,11.4,"The Panopticon",0.29},
    {-1504.4,-390.1,"Easter Bay Airport",0.29},
    {-2306.5,1917.4,"San Fierro Bay",0.29},
    {-2586.6,-620.8,"Missionary Hill",0.29},
    {1792.3,-2562.6,"Los Santos International",0.29},
    {2528.0,-518.9,"North Rock",0.31},
    {164.8,1889.0,"Restricted Area",0.31},
    {-2867.8,899.0,"Palisades",0.32},
    {-107.6,36.6,"Blueberry Acres",0.32},
    {1617.4,1543.2,"Las Venturas Airport",0.32},
    {-2547.1,2449.0,"Bayside",0.33},
    {907.4,-9.9,"Fern Ridge",0.33},
    {-2794.0,27.4,"Ocean Flats",0.33},
    {-1986.8,-857.7,"Foster Valley",0.34},
    {-126.3,1023.4,"Fort Carson",0.34},
    {-1984.0,21.3,"Doherty",0.35},
    {-138.6,-1974.4,"Los Santos Inlet",0.35},
    {-1519.0,414.1,"Easter Basin",0.35},
    {-2128.2,1051.5,"Calton Heights",0.35},
    {990.8,2116.7,"Whitewood Estates",0.37},
    {598.9,871.3,"Hunter Quarry",0.37},
    {-1058.9,-1052.2,"The Farm",0.38},
    {2591.5,-2513.8,"Ocean Docks",0.38},
    {2368.6,39.7,"Palomino Creek",0.38},
    {1089.9,-2247.6,"Verdant Bluffs",0.38},
    {-390.9,-1462.6,"Flint Range",0.39},
    {495.2,-1929.0,"Santa Maria Beach",0.39},
    {1507.0,2013.0,"Redsands West",0.40},
    {2355.3,1073.2,"Come-A-Lot",0.40},
    {501.5,1441.8,"Octane Springs",0.40},
    {236.5,2507.5,"Verdant Meadows",0.41},
    {-2144.6,-2398.2,"Angel Pine",0.41},
    {1638.3,-959.4,"Mulholland Intersection",0.41},
    {2835.8,2303.5,"Creek",0.42},
    {1285.5,306.4,"Montgomery",0.43},
    {-2292.1,21.3,"Garcia",0.44},
    {-1419.9,926.3,"Esplanade East",0.45},
    {-1760.5,1475.7,"Esplanade North",0.45},
    {-724.9,2042.3,"The Sherman Dam",0.45},
    {-622.3,-539.3,"Fallen Tree",0.46},
    {-746.6,2396.9,"Arco del Oeste",0.46},
    {789.0,-1988.8,"Verona Beach",0.46},
    {2717.5,1841.3,"Julius Thruway East",0.47},
    {2386.9,2372.7,"Roca Escalante",0.47},
    {-2403.6,1163.6,"Juniper Hollow",0.47},
    {-2403.6,773.4,"Juniper Hill",0.47},
    {2423.8,2107.5,"Old Venturas Strip",0.48},
    {2363.9,1293.2,"The Camel's Toe",0.48},
    {-2637.1,1030.9,"Paradiso",0.48},
    {2719.9,809.9,"Rockshore East",0.48},
    {-1789.3,661.3,"Downtown",0.48},
    {-336.5,2399.0,"El Castillo del Diablo",0.49},
    {227.1,-34.0,"Blueberry",0.50},
    {1326.0,2615.2,"Prickle Pine",0.50},
    {1617.4,1003.2,"LVA Freight Depot",0.50},
    {-991.3,-1729.0,"Leafy Hollow",0.50},
    {2187.3,709.8,"Rockshore West",0.51},
    {1221.8,-1273.5,"Market",0.51},
    {2853.5,-1309.3,"East Beach",0.53},
    {1540.8,-610.2,"Mulholland",0.53},
    {-1508.7,2638.2,"El Quebrados",0.54},
    {720.9,-539.8,"Dillimore",0.55},
    {-274.0,1542.3,"'The Big Ear'",0.55},
    {1080.9,1564.7,"Blackfield",0.55},
    {2530.9,1583.2,"Pilgrim",0.55},
    {2309.8,2762.4,"Spinybed",0.55},
    {-1786.5,960.3,"Financial",0.55},
    {1237.9,2375.2,"Pilson Intersection",0.55},
    {-2502.3,256.6,"Queens",0.55},
    {2831.5,-1989.9,"Playa del Seville",0.57},
    {-2637.1,625.9,"Santa Flora",0.57},
    {2124.7,2355.5,"The Emerald Isle",0.57},
    {2836.6,1743.1,"Sobell Rail Yards",0.58},
    {2457.1,-1040.0,"Las Colinas",0.58},
    {-85.3,-1436.7,"Flint Intersection",0.59},
    {31.8,1420.5,"Lil' Probe Inn",0.59},
    {-2678.9,1917.4,"Gant Bridge",0.59},
    {484.4,-1139.6,"Richman",0.60},
    {1934.7,-1225.8,"Glen Park",0.61},
    {2836.6,1374.0,"Linden Station",0.61},
    {-210.4,-608.5,"Flint Water",0.61},
    {1690.6,709.8,"Randolph Industrial Estate",0.61},
    {-2120.2,2635.8,"Bayside Tunnel",0.61},
    {1797.4,1603.0,"Harry Gold Parkway",0.62},
    {2624.1,2744.1,"K.A.C.C. Military Fuels",0.62},
    {2668.1,223.8,"Hankypanky Point",0.62},
    {2561.3,1897.7,"Starfish Casino",0.63},
    {2262.4,1463.2,"Royal Casino",0.63},
    {2262.4,1623.2,"Caligula's Palace",0.63},
    {1962.0,2107.3,"Redsands East",0.64},
    {2604.8,473.9,"San Andreas Sound",0.64},
    {2427.7,-1787.6,"Ganton",0.65},
    {2024.4,-109.8,"Fisher's Lagoon",0.65},
    {1271.1,919.9,"Blackfield Intersection",0.66},
    {-244.0,2698.6,"Las Payasadas",0.66},
    {-826.3,2729.7,"Valle Ocultado",0.66},
    {1891.6,-2016.1,"El Corona",0.66},
    {-694.6,1794.5,"Sherman Reservoir",0.66},
    {-2502.3,-83.9,"Hashbury",0.67},
    {2057.4,1283.2,"The Strip",0.67},
    {-2458.2,-289.0,"Avispa Country Club",0.67},
    {-2730.6,367.9,"City Hall",0.67},
    {1922.4,1586.2,"Pirates in Men's Pants",0.68},
    {-822.7,1516.7,"Las Barrancas",0.68},
    {1072.1,-334.1,"Hilltop Farm",0.68},
    {1968.6,-1526.0,"Idlewood",0.69},
    {1287.4,2793.2,"Yellow Bell Golf Course",0.69},
    {1691.5,2508.2,"Julius Thruway North",0.69},
    {1922.4,973.2,"The Four Dragons Casino",0.70},
    {-2637.1,1379.4,"Battery Point",0.70},
    {749.6,-1690.9,"Marina",0.70},
    {1512.9,-1782.3,"Commerce",0.70},
    {-2202.2,319.4,"King's",0.71},
    {2432.8,-1956.0,"Willowfield",0.71},
    {2836.6,1071.1,"Linden Side",0.71},
    {-990.5,1265.2,"Robada Intersection",0.71},
    {1962.0,1937.5,"The Visage",0.72},
    {2664.7,-1264.2,"Los Flores",0.72},
    {1217.0,1703.3,"Julius Thruway West",0.73},
    {1922.4,1183.2,"The Pink Swan",0.73},
    {1466.8,709.8,"Blackfield Chapel",0.74},
    {-2253.2,2375.8,"Bayside Marina",0.75},
    {1910.2,709.8,"Last Dime Motel",0.75},
    {1922.4,1376.2,"The High Roller",0.76},
    {2521.9,-1294.7,"East Los Santos",0.77},
    {1080.9,1124.0,"Greenglass College",0.78},
    {1917.4,843.2,"Julius Thruway South",0.78},
    {-1419.9,810.9,"Garver Bridge",0.78},
    {1594.3,-1360.9,"Downtown Los Santos",0.78},
    {2169.2,-1291.4,"Jefferson",0.79},
    {257.6,1413.1,"Green Palms",0.80},
    {-1044.6,-673.1,"Easter Bay Chemicals",0.82},
    {-2176.4,661.3,"Chinatown",0.83},
    {518.7,461.1,"Fallow Bridge",0.84},
    {870.1,-1220.5,"Vinewood",0.87},
    {-1276.9,713.7,"Kincaid Bridge",0.88},
    {1024.6,-1034.0,"Temple",0.90},
    {1646.2,277.8,"Montgomery Intersection",0.90},
    {2299.9,1833.2,"The Clown's Pocket",0.90},
    {556.9,-1310.1,"Rodeo",0.91},
    {-1577.9,-781.6,"Easter Tunnel",0.91},
    {-341.2,1802.8,"Regular Tom",0.98},
    {1185.0,-1763.2,"Conference Center",0.99},
    {1512.2,-1649.9,"Pershing Square",1.04},
    {1724.9,484.5,"The Mako Span",1.06},
    {-172.2,384.9,"Martin Bridge",1.11},
    {682.5,315.4,"Hampton Barns",1.18},
    {-286.9,2170.3,"Las Brujas",1.23},
    {-1964.9,140.5,"Cranberry Station",1.25},
    {1757.3,-1782.3,"Little Mexico",1.30},
    {-1324.9,2556.9,"Aldea Malvada",1.43},
    {1435.0,2643.9,"Yellow Bell Station",1.50},
    {826.7,-1360.6,"Market Station",1.69},
    {-359.3,-1026.5,"Beacon Hill",1.69},
    {1752.6,-1952.3,"Unity Station",2.19},
    {2766.8,445.6,"Frederick Bridge",2.24},
    {-1617.1,-2247.6,"Shady Cabin",2.40},
}
function data.decor(dl,p,x0,y0)
    local s=data.sky
    local w,h=p.w,p.h
    if not settings.labels then return end
    local scale=fonts.scale
    local zoom=p.ppm/scale
    if zoom>5 then return end
    local used={}
    for i,q in ipairs(data.places) do
        local a=i<=8 and clamp((.47-zoom)*6,0,1) or clamp((zoom-q[4]*.76)*6,0,1)*clamp((5-zoom)/2,0,1)
        if a>.03 then
            local x,y=worldToCanvas(p,q[1],q[2],groundZ(q[1],q[2]))
            if x>0 and x<w and y>0 and y<h then
                local title=q[3]
                local size=imgui.CalcTextSize(title)
                local rx,ry=size.x*.5+7*scale,size.y*.5+3*scale
                local ok=x>rx+8 and x<w-rx-8 and y>ry+8 and y<h-ry-8
                    and not (x>w-85*scale and y<65*scale) and not (x<170*scale and y>h-55*scale) and not (x>w-245*scale and y>h-85*scale)
                if ok then
                    for _,b in ipairs(used) do
                        if math.abs(x-b[1])<rx+b[3]+9 and math.abs(y-b[2])<ry+b[4]+6 then ok=false;break end
                    end
                end
                if ok then
                    used[#used+1]={x,y,rx,ry}
                    A.x,A.y,B.x,B.y=x0+x-rx,y0+y-ry,x0+x+rx,y0+y+ry
                    lib.ImDrawList_AddRectFilled(dl,A,B,U32(24,21,37,math.floor(151*a)),5*scale,15)
                    A.x,A.y=math.floor(x0+x-size.x*.5),math.floor(y0+y-size.y*.5)
                    lib.ImDrawList_AddText(dl,A,U32(255,246,232,math.floor(255*a)),title,nil)
                end
            end
        end
    end
end


data.districts={
{-2395.14,-222.589,-5.34058e-005,-2354.09,-204.792,200.0,"Garcia"},
{-2667.81,-302.135,-28.8305,-2646.4,-262.32,71.1695,"Avispa Country Club"},
{-1632.83,-2263.44,-3.05176e-005,-1601.33,-2231.79,200.0,"Shady Cabin"},
{2381.68,-1494.03,-89.0839,2421.03,-1454.35,110.916,"East Los Santos"},
{1236.63,1163.41,-89.0839,1277.05,1203.28,110.916,"LVA Freight Depot"},
{1277.05,1044.69,-89.0839,1315.35,1087.63,110.916,"Blackfield Intersection"},
{1252.33,-926.999,-89.0839,1357.0,-910.17,110.916,"Temple"},
{1315.35,1044.69,-89.0839,1375.6,1087.63,110.916,"LVA Freight Depot"},
{-2550.04,-355.493,0.0,-2470.04,-318.493,39.7,"Avispa Country Club"},
{-1354.39,-287.398,15.4061,-1315.42,-209.543,25.4061,"Easter Bay Airport"},
{2581.73,-1454.35,-89.0839,2632.83,-1393.42,110.916,"Los Flores"},
{-1132.82,-787.391,0.0,-956.476,-768.027,200.0,"Easter Bay Chemicals"},
{1370.85,-1170.87,-89.0839,1463.9,-1130.85,110.916,"Downtown Los Santos"},
{-1620.3,1176.52,-4.57764e-005,-1580.01,1274.26,200.0,"Esplanade East"},
{1582.44,347.457,0.0,1664.62,401.75,200.0,"Montgomery Intersection"},
{2759.25,296.501,0.0,2774.25,594.757,200.0,"Frederick Bridge"},
{1507.51,-1385.21,110.916,1582.55,-1325.31,335.916,"Downtown Los Santos"},
{1692.62,-1971.8,-20.4921,1812.62,-1932.8,79.5079,"Unity Station"},
{2185.33,-1210.74,-89.0839,2281.45,-1154.59,110.916,"Jefferson"},
{1318.13,-910.17,-89.0839,1357.0,-768.027,110.916,"Mulholland"},
{-2361.51,-417.199,0.0,-2270.04,-355.493,200.0,"Avispa Country Club"},
{1996.91,-1449.67,-89.0839,2056.86,-1350.72,110.916,"Jefferson"},
{1236.63,2142.86,-89.084,1297.47,2243.23,110.916,"Julius Thruway West"},
{2124.66,-1494.03,-89.0839,2266.21,-1449.67,110.916,"Jefferson"},
{2437.39,1858.1,-39.0839,2495.09,1970.85,60.9161,"Starfish Casino"},
{1848.4,2478.49,-89.0839,1938.8,2553.49,110.916,"Julius Thruway North"},
{422.68,-1570.2,-89.0839,466.223,-1406.05,110.916,"Rodeo"},
{1391.05,-1026.33,-89.0839,1463.9,-926.999,110.916,"Downtown Los Santos"},
{1704.59,2243.23,-89.0839,1777.39,2342.83,110.916,"Redsands West"},
{-2470.04,-355.493,0.0,-2270.04,-318.493,46.1,"Avispa Country Club"},
{1758.9,-1722.26,-89.0839,1812.62,-1577.59,110.916,"Little Mexico"},
{1375.6,823.228,-89.084,1457.39,919.447,110.916,"Blackfield Intersection"},
{-399.633,-1075.52,-1.48904,-319.033,-977.516,198.511,"Beacon Hill"},
{787.461,-1410.93,-34.1263,866.009,-1310.21,65.8737,"Market Station"},
{334.503,-1501.95,-89.0839,422.68,-1406.05,110.916,"Rodeo"},
{225.165,-1369.62,-89.0839,334.503,-1292.07,110.916,"Richman"},
{1724.76,-1250.9,-89.0839,1812.62,-1150.87,110.916,"Downtown Los Santos"},
{2027.4,1703.23,-89.0839,2137.4,1783.23,110.916,"The Strip"},
{2811.25,1229.59,-39.594,2861.25,1407.59,60.406,"Linden Station"},
{1378.33,-1130.85,-89.0838,1463.9,-1026.33,110.916,"Downtown Los Santos"},
{1197.39,1044.69,-89.0839,1277.05,1163.39,110.916,"Blackfield Intersection"},
{1073.22,-1842.27,-89.0839,1323.9,-1804.21,110.916,"Conference Center"},
{1451.4,347.457,-6.10352e-005,1582.44,420.802,200.0,"Montgomery"},
{-2270.04,-430.276,-0.00012207,-2178.69,-324.114,200.0,"Foster Valley"},
{1325.6,596.349,-89.084,1375.6,795.01,110.916,"Blackfield Chapel"},
{-1315.42,-405.388,15.4061,-1264.4,-209.543,25.4061,"Easter Bay Airport"},
{1377.48,2600.43,-21.9263,1492.45,2687.36,78.0737,"Yellow Bell Station"},
{1096.47,-910.17,-89.0838,1169.13,-768.027,110.916,"Mulholland"},
{1457.46,2723.23,-89.0839,1534.56,2863.23,110.916,"Yellow Bell Golf Course"},
{2027.4,1783.23,-89.084,2162.39,1863.23,110.916,"The Strip"},
{2056.86,-1210.74,-89.0839,2185.33,-1126.32,110.916,"Jefferson"},
{952.604,-937.184,-89.0839,1096.47,-860.619,110.916,"Mulholland"},
{-1372.14,2498.52,0.0,-1277.59,2615.35,200.0,"Aldea Malvada"},
{2126.86,-1126.32,-89.0839,2185.33,-934.489,110.916,"Las Colinas"},
{1994.33,-1100.82,-89.0839,2056.86,-920.815,110.916,"Las Colinas"},
{647.557,-954.662,-89.0839,768.694,-860.619,110.916,"Richman"},
{1277.05,1087.63,-89.0839,1375.6,1203.28,110.916,"LVA Freight Depot"},
{1377.39,2433.23,-89.0839,1534.56,2507.23,110.916,"Julius Thruway North"},
{2201.82,-2095.0,-89.0839,2324.0,-1989.9,110.916,"Willowfield"},
{1704.59,2342.83,-89.0839,1848.4,2433.23,110.916,"Julius Thruway North"},
{1252.33,-1130.85,-89.0839,1378.33,-1026.33,110.916,"Temple"},
{1701.9,-1842.27,-89.0839,1812.62,-1722.26,110.916,"Little Mexico"},
{-2411.22,373.539,0.0,-2253.54,458.411,200.0,"Queens"},
{225.165,-1292.07,-89.084,466.223,-1235.07,110.916,"Richman"},
{1252.33,-1026.33,-89.0839,1391.05,-926.999,110.916,"Temple"},
{-1490.33,-209.543,15.4061,-1264.4,-148.388,25.4061,"Easter Bay Airport"},
{2266.26,-1494.03,-89.0839,2381.68,-1372.04,110.916,"East Los Santos"},
{2623.18,943.235,-89.0839,2749.9,1055.96,110.916,"Julius Thruway East"},
{2541.7,-1941.4,-89.0839,2703.58,-1852.87,110.916,"Willowfield"},
{2056.86,-1126.32,-89.0839,2126.86,-920.815,110.916,"Las Colinas"},
{2625.16,2202.76,-89.0839,2685.16,2442.55,110.916,"Julius Thruway East"},
{-2007.83,56.3063,0.0,-1922.0,224.782,100.0,"Cranberry Station"},
{225.165,-1501.95,-89.0839,334.503,-1369.62,110.916,"Rodeo"},
{-365.167,2123.01,-3.05176e-005,-208.57,2217.68,200.0,"Las Brujas"},
{2536.43,2442.55,-89.0839,2685.16,2542.55,110.916,"Julius Thruway East"},
{334.503,-1406.05,-89.0839,466.223,-1292.07,110.916,"Rodeo"},
{647.557,-1227.28,-89.0839,787.461,-1118.28,110.916,"Vinewood"},
{422.68,-1684.65,-89.0839,558.099,-1570.2,110.916,"Rodeo"},
{2498.21,2542.55,-89.0839,2685.16,2626.55,110.916,"Julius Thruway North"},
{1974.63,-2394.33,-39.0839,2089.0,-2256.59,60.9161,"Los Santos International"},
{1724.76,-1430.87,-89.0839,1812.62,-1250.9,110.916,"Downtown Los Santos"},
{225.165,-1684.65,-89.0839,312.803,-1501.95,110.916,"Rodeo"},
{2056.86,-1449.67,-89.0839,2266.21,-1372.04,110.916,"Jefferson"},
{603.035,264.312,0.0,761.994,366.572,200.0,"Hampton Barns"},
{1096.47,-1130.84,-89.0838,1252.33,-1026.33,110.916,"Temple"},
{-1087.93,855.37,-89.0839,-961.95,986.281,110.916,"Kincaid Bridge"},
{1046.15,-1722.26,-89.0839,1161.52,-1577.59,110.916,"Verona Beach"},
{1323.9,-1722.26,-89.0839,1440.9,-1577.59,110.916,"Commerce"},
{1357.0,-926.999,-89.0838,1463.9,-768.027,110.916,"Mulholland"},
{466.223,-1570.2,-89.0839,558.099,-1385.07,110.916,"Rodeo"},
{911.802,-860.619,-89.0838,1096.47,-768.027,110.916,"Mulholland"},
{768.694,-954.662,-89.0838,952.604,-860.619,110.916,"Mulholland"},
{2377.39,788.894,-89.0839,2537.39,897.901,110.916,"Julius Thruway South"},
{1812.62,-1852.87,-89.0839,1971.66,-1742.31,110.916,"Idlewood"},
{2089.0,-2394.33,-89.0839,2201.82,-2235.84,110.916,"Ocean Docks"},
{1370.85,-1577.59,-89.084,1463.9,-1384.95,110.916,"Commerce"},
{2121.4,2508.23,-89.0839,2237.4,2663.17,110.916,"Julius Thruway North"},
{1096.47,-1026.33,-89.0839,1252.33,-910.17,110.916,"Temple"},
{1812.62,-1449.67,-89.0839,1996.91,-1350.72,110.916,"Glen Park"},
{-1242.98,-50.0963,0.0,-1213.91,578.396,200.0,"Easter Bay Airport"},
{-222.179,293.324,0.0,-122.126,476.465,200.0,"Martin Bridge"},
{2106.7,1863.23,-89.0839,2162.39,2202.76,110.916,"The Strip"},
{2541.7,-2059.23,-89.0839,2703.58,-1941.4,110.916,"Willowfield"},
{807.922,-1577.59,-89.0839,926.922,-1416.25,110.916,"Marina"},
{1457.37,1143.21,-89.0839,1777.4,1203.28,110.916,"Las Venturas Airport"},
{1812.62,-1742.31,-89.0839,1951.66,-1602.31,110.916,"Idlewood"},
{-1580.01,1025.98,-6.10352e-005,-1499.89,1274.26,200.0,"Esplanade East"},
{1370.85,-1384.95,-89.0839,1463.9,-1170.87,110.916,"Downtown Los Santos"},
{1664.62,401.75,0.0,1785.14,567.203,200.0,"The Mako Span"},
{312.803,-1684.65,-89.0839,422.68,-1501.95,110.916,"Rodeo"},
{2051.63,-2597.26,-39.0839,2152.45,-2394.33,60.9161,"Los Santos International"},
{1440.9,-1722.26,-89.0839,1583.5,-1577.59,110.916,"Pershing Square"},
{687.802,-860.619,-89.0839,911.802,-768.027,110.916,"Mulholland"},
{-2741.07,1490.47,-6.10352e-005,-2616.4,1659.68,200.0,"Gant Bridge"},
{2185.33,-1154.59,-89.0839,2281.45,-934.489,110.916,"Las Colinas"},
{1169.13,-910.17,-89.0838,1318.13,-768.027,110.916,"Mulholland"},
{1938.8,2508.23,-89.0839,2121.4,2624.23,110.916,"Julius Thruway North"},
{1667.96,-1577.59,-89.0839,1812.62,-1430.87,110.916,"Commerce"},
{72.6481,-1544.17,-89.0839,225.165,-1404.97,110.916,"Rodeo"},
{2536.43,2202.76,-89.0839,2625.16,2442.55,110.916,"Roca Escalante"},
{72.6481,-1684.65,-89.084,225.165,-1544.17,110.916,"Rodeo"},
{952.663,-1310.21,-89.0839,1072.66,-1130.85,110.916,"Market"},
{2632.74,-1135.04,-89.0839,2747.74,-945.035,110.916,"Las Colinas"},
{861.085,-674.885,-89.0839,1156.55,-600.896,110.916,"Mulholland"},
{-2253.54,373.539,-9.15527e-005,-1993.28,458.411,200.0,"King's"},
{1848.4,2342.83,-89.084,2011.94,2478.49,110.916,"Redsands East"},
{-1580.01,744.267,-6.10352e-005,-1499.89,1025.98,200.0,"Downtown"},
{1046.15,-1804.21,-89.0839,1323.9,-1722.26,110.916,"Conference Center"},
{647.557,-1118.28,-89.0839,787.461,-954.662,110.916,"Richman"},
{-2994.49,277.411,-9.15527e-005,-2867.85,458.411,200.0,"Ocean Flats"},
{964.391,930.89,-89.0839,1166.53,1044.69,110.916,"Greenglass College"},
{1812.62,-1100.82,-89.0839,1994.33,-973.38,110.916,"Glen Park"},
{1375.6,919.447,-89.0839,1457.37,1203.28,110.916,"LVA Freight Depot"},
{-405.77,1712.86,-3.05176e-005,-276.719,1892.75,200.0,"Regular Tom"},
{1161.52,-1722.26,-89.0839,1323.9,-1577.59,110.916,"Verona Beach"},
{2281.45,-1372.04,-89.084,2381.68,-1135.04,110.916,"East Los Santos"},
{2137.4,1703.23,-89.0839,2437.39,1783.23,110.916,"Caligula's Palace"},
{1951.66,-1742.31,-89.0839,2124.66,-1602.31,110.916,"Idlewood"},
{2624.4,1383.23,-89.084,2685.16,1783.23,110.916,"Pilgrim"},
{2124.66,-1742.31,-89.0839,2222.56,-1494.03,110.916,"Idlewood"},
{-2533.04,458.411,0.0,-2329.31,578.396,200.0,"Queens"},
{-1871.72,1176.42,-4.57764e-005,-1620.3,1274.26,200.0,"Downtown"},
{1583.5,-1722.26,-89.0839,1758.9,-1577.59,110.916,"Commerce"},
{2381.68,-1454.35,-89.0839,2462.13,-1135.04,110.916,"East Los Santos"},
{647.712,-1577.59,-89.0838,807.922,-1416.25,110.916,"Marina"},
{72.6481,-1404.97,-89.0839,225.165,-1235.07,110.916,"Richman"},
{647.712,-1416.25,-89.0839,787.461,-1227.28,110.916,"Vinewood"},
{2222.56,-1628.53,-89.0839,2421.03,-1494.03,110.916,"East Los Santos"},
{558.099,-1684.65,-89.0839,647.522,-1384.93,110.916,"Rodeo"},
{-1709.71,-833.034,-1.52588e-005,-1446.01,-730.118,200.0,"Easter Tunnel"},
{466.223,-1385.07,-89.0839,647.522,-1235.07,110.916,"Rodeo"},
{1817.39,2202.76,-89.0839,2011.94,2342.83,110.916,"Redsands East"},
{1515.81,1586.4,-12.5,1729.95,1714.56,87.5,"Las Venturas Airport"},
{2162.39,1783.23,-89.0839,2437.39,1883.23,110.916,"The Clown's Pocket"},
{1971.66,-1852.87,-89.0839,2222.56,-1742.31,110.916,"Idlewood"},
{1546.65,208.164,0.0,1745.83,347.457,200.0,"Montgomery Intersection"},
{2089.0,-2235.84,-89.0839,2201.82,-1989.9,110.916,"Willowfield"},
{952.663,-1130.84,-89.084,1096.47,-937.184,110.916,"Temple"},
{1848.4,2553.49,-89.0839,1938.8,2863.23,110.916,"Prickle Pine"},
{-1213.91,950.022,-89.0839,-1087.93,1178.93,110.916,"Garver Bridge"},
{-1339.89,828.129,-89.0839,-1213.91,1057.04,110.916,"Garver Bridge"},
{-1213.91,721.111,-89.0839,-1087.93,950.022,110.916,"Kincaid Bridge"},
{-1339.89,599.218,-89.0839,-1213.91,828.129,110.916,"Kincaid Bridge"},
{930.221,-2006.78,-89.0839,1073.22,-1804.21,110.916,"Verona Beach"},
{1073.22,-2006.78,-89.0839,1249.62,-1842.27,110.916,"Verdant Bluffs"},
{787.461,-1130.84,-89.0839,952.604,-954.662,110.916,"Vinewood"},
{787.461,-1310.21,-89.0838,952.663,-1130.84,110.916,"Vinewood"},
{1463.9,-1577.59,-89.0839,1667.96,-1430.87,110.916,"Commerce"},
{787.461,-1416.25,-89.0838,1072.66,-1310.21,110.916,"Market"},
{2377.39,596.349,-89.084,2537.39,788.894,110.916,"Rockshore West"},
{2237.4,2542.55,-89.0839,2498.21,2663.17,110.916,"Julius Thruway North"},
{2632.83,-1668.13,-89.0839,2747.74,-1393.42,110.916,"East Beach"},
{434.341,366.572,0.0,603.035,555.68,200.0,"Fallow Bridge"},
{2089.0,-1989.9,-89.0839,2324.0,-1852.87,110.916,"Willowfield"},
{-2274.17,578.396,-7.62939e-005,-2078.67,744.17,200.0,"Chinatown"},
{-208.57,2337.18,0.0,8.42999,2487.18,200.0,"El Castillo del Diablo"},
{2324.0,-2145.1,-89.084,2703.58,-2059.23,110.916,"Ocean Docks"},
{-1132.82,-768.027,0.0,-956.476,-578.118,200.0,"Easter Bay Chemicals"},
{1817.39,1703.23,-89.0839,2027.4,1863.23,110.916,"The Visage"},
{-2994.49,-430.276,-0.00012207,-2831.89,-222.589,200.0,"Ocean Flats"},
{321.356,-860.619,-89.0839,687.802,-768.027,110.916,"Richman"},
{176.581,1305.45,-3.05176e-005,338.658,1520.72,200.0,"Green Palms"},
{321.356,-768.027,-89.0839,700.794,-674.885,110.916,"Richman"},
{2162.39,1883.23,-89.0839,2437.39,2012.18,110.916,"Starfish Casino"},
{2747.74,-1668.13,-89.0839,2959.35,-1498.62,110.916,"East Beach"},
{2056.86,-1372.04,-89.0839,2281.45,-1210.74,110.916,"Jefferson"},
{1463.9,-1290.87,-89.084,1724.76,-1150.87,110.916,"Downtown Los Santos"},
{1463.9,-1430.87,-89.084,1724.76,-1290.87,110.916,"Downtown Los Santos"},
{-1499.89,696.442,-179.615,-1339.89,925.353,20.3848,"Garver Bridge"},
{1457.39,823.228,-89.0839,2377.39,863.229,110.916,"Julius Thruway South"},
{2421.03,-1628.53,-89.0839,2632.83,-1454.35,110.916,"East Los Santos"},
{964.391,1044.69,-89.0839,1197.39,1203.22,110.916,"Greenglass College"},
{2747.74,-1120.04,-89.0839,2959.35,-945.035,110.916,"Las Colinas"},
{737.573,-768.027,-89.0838,1142.29,-674.885,110.916,"Mulholland"},
{2201.82,-2730.88,-89.0839,2324.0,-2418.33,110.916,"Ocean Docks"},
{2462.13,-1454.35,-89.0839,2581.73,-1135.04,110.916,"East Los Santos"},
{2222.56,-1722.33,-89.0839,2632.83,-1628.53,110.916,"Ganton"},
{-2831.89,-430.276,-6.10352e-005,-2646.4,-222.589,200.0,"Avispa Country Club"},
{1970.62,-2179.25,-89.0839,2089.0,-1852.87,110.916,"Willowfield"},
{-1982.32,1274.26,-4.57764e-005,-1524.24,1358.9,200.0,"Esplanade North"},
{1817.39,1283.23,-89.0839,2027.39,1469.23,110.916,"The High Roller"},
{2201.82,-2418.33,-89.0837,2324.0,-2095.0,110.916,"Ocean Docks"},
{1823.08,596.349,-89.0839,1997.22,823.228,110.916,"Last Dime Motel"},
{-2353.17,2275.79,0.0,-2153.17,2475.79,200.0,"Bayside Marina"},
{-2329.31,458.411,-7.62939e-005,-1993.28,578.396,200.0,"King's"},
{1692.62,-2179.25,-89.0839,1812.62,-1842.27,110.916,"El Corona"},
{1375.6,596.349,-89.084,1558.09,823.228,110.916,"Blackfield Chapel"},
{1817.39,1083.23,-89.0839,2027.39,1283.23,110.916,"The Pink Swan"},
{1197.39,1163.39,-89.0839,1236.63,2243.23,110.916,"Julius Thruway West"},
{2581.73,-1393.42,-89.0839,2747.74,-1135.04,110.916,"Los Flores"},
{1817.39,1863.23,-89.0839,2106.7,2011.83,110.916,"The Visage"},
{1938.8,2624.23,-89.0839,2121.4,2861.55,110.916,"Prickle Pine"},
{851.449,-1804.21,-89.0839,1046.15,-1577.59,110.916,"Verona Beach"},
{-1119.01,1178.93,-89.084,-862.025,1351.45,110.916,"Robada Intersection"},
{2749.9,943.235,-89.0839,2923.39,1198.99,110.916,"Linden Side"},
{2703.58,-2302.33,-89.0839,2959.35,-2126.9,110.916,"Ocean Docks"},
{2324.0,-2059.23,-89.0839,2541.7,-1852.87,110.916,"Willowfield"},
{-2411.22,265.243,-9.15527e-005,-1993.28,373.539,200.0,"King's"},
{1323.9,-1842.27,-89.0839,1701.9,-1722.26,110.916,"Commerce"},
{1269.13,-768.027,-89.0839,1414.07,-452.425,110.916,"Mulholland"},
{647.712,-1804.21,-89.0839,851.449,-1577.59,110.916,"Marina"},
{-2741.07,1268.41,-4.57764e-005,-2533.04,1490.47,200.0,"Battery Point"},
{1817.39,863.232,-89.084,2027.39,1083.23,110.916,"The Four Dragons Casino"},
{964.391,1203.22,-89.084,1197.39,1403.22,110.916,"Blackfield"},
{1534.56,2433.23,-89.0839,1848.4,2583.23,110.916,"Julius Thruway North"},
{1117.4,2723.23,-89.0839,1457.46,2863.23,110.916,"Yellow Bell Golf Course"},
{1812.62,-1602.31,-89.0839,2124.66,-1449.67,110.916,"Idlewood"},
{1297.47,2142.86,-89.084,1777.39,2243.23,110.916,"Redsands West"},
{-2270.04,-324.114,-0.00012207,-1794.92,-222.589,200.0,"Doherty"},
{967.383,-450.39,-3.05176e-005,1176.78,-217.9,200.0,"Hilltop Farm"},
{-926.13,1398.73,-3.05176e-005,-719.234,1634.69,200.0,"Las Barrancas"},
{1817.39,1469.23,-89.084,2027.4,1703.23,110.916,"Pirates in Men's Pants"},
{-2867.85,277.411,-9.15527e-005,-2593.44,458.411,200.0,"City Hall"},
{-2646.4,-355.493,0.0,-2270.04,-222.589,200.0,"Avispa Country Club"},
{2027.4,863.229,-89.0839,2087.39,1703.23,110.916,"The Strip"},
{-2593.44,-222.589,-0.000106812,-2411.22,54.722,200.0,"Hashbury"},
{1852.0,-2394.33,-89.0839,2089.0,-2179.25,110.916,"Los Santos International"},
{1098.31,1726.22,-89.0839,1197.39,2243.23,110.916,"Whitewood Estates"},
{-789.737,1659.68,-89.084,-599.505,1929.41,110.916,"Sherman Reservoir"},
{1812.62,-2179.25,-89.0839,1970.62,-1852.87,110.916,"El Corona"},
{-1700.01,744.267,-6.10352e-005,-1580.01,1176.52,200.0,"Downtown"},
{-2178.69,-1250.97,0.0,-1794.92,-1115.58,200.0,"Foster Valley"},
{-354.332,2580.36,2.09808e-005,-133.625,2816.82,200.0,"Las Payasadas"},
{-936.668,2611.44,2.09808e-005,-715.961,2847.9,200.0,"Valle Ocultado"},
{1166.53,795.01,-89.0839,1375.6,1044.69,110.916,"Blackfield Intersection"},
{1916.99,-233.323,-100.0,2131.72,13.8002,200.0,"Fisher's Lagoon"},
{2222.56,-1852.87,-89.0839,2632.83,-1722.33,110.916,"Ganton"},
{2450.39,385.503,-100.0,2759.25,562.349,200.0,"San Andreas Sound"},
{-1213.91,-730.118,0.0,-1132.82,-50.0963,200.0,"Easter Bay Airport"},
{1817.39,2011.83,-89.0839,2106.7,2202.76,110.916,"Redsands East"},
{2087.39,1383.23,-89.0839,2437.39,1543.23,110.916,"Royal Casino"},
{2087.39,1543.23,-89.0839,2437.39,1703.23,110.916,"Caligula's Palace"},
{72.6481,-1235.07,-89.0839,321.356,-1008.15,110.916,"Richman"},
{2437.39,1783.23,-89.0839,2685.16,2012.18,110.916,"Starfish Casino"},
{1400.97,-2669.26,-39.0839,2189.82,-2597.26,60.9161,"Los Santos International"},
{1281.13,-452.425,-89.0839,1641.13,-290.913,110.916,"Mulholland"},
{-1982.32,744.17,-6.10352e-005,-1871.72,1274.26,200.0,"Downtown"},
{2576.92,62.1579,0.0,2759.25,385.503,200.0,"Hankypanky Point"},
{2498.21,2626.55,-89.0839,2749.9,2861.55,110.916,"K.A.C.C. Military Fuels"},
{1777.39,863.232,-89.0839,1817.39,2342.83,110.916,"Harry Gold Parkway"},
{-2290.19,2548.29,-89.084,-1950.19,2723.29,110.916,"Bayside Tunnel"},
{2324.0,-2302.33,-89.0839,2703.58,-2145.1,110.916,"Ocean Docks"},
{321.356,-1044.07,-89.0839,647.557,-860.619,110.916,"Richman"},
{1558.09,596.349,-89.084,1823.08,823.235,110.916,"Randolph Industrial Estate"},
{2632.83,-1852.87,-89.0839,2959.35,-1668.13,110.916,"East Beach"},
{-314.426,-753.874,-89.0839,-106.339,-463.073,110.916,"Flint Water"},
{19.6074,-404.136,3.8147e-006,349.607,-220.137,200.0,"Blueberry"},
{2749.9,1198.99,-89.0839,2923.39,1548.99,110.916,"Linden Station"},
{1812.62,-1350.72,-89.0839,2056.86,-1100.82,110.916,"Glen Park"},
{-1993.28,265.243,-9.15527e-005,-1794.92,578.396,200.0,"Downtown"},
{-2178.69,-2189.91,-47.9166,-2030.12,-1771.66,576.083,"Mount Chiliad"},
{1377.39,2243.23,-89.0839,1704.59,2433.23,110.916,"Redsands West"},
{321.356,-1235.07,-89.0839,647.522,-1044.07,110.916,"Richman"},
{-2741.45,1659.68,-6.10352e-005,-2616.4,2175.15,200.0,"Gant Bridge"},
{-90.2183,1286.85,-3.05176e-005,153.859,1554.12,200.0,"Lil' Probe Inn"},
{-187.7,-1596.76,-89.0839,17.0632,-1276.6,110.916,"Flint Intersection"},
{2281.45,-1135.04,-89.0839,2632.74,-945.035,110.916,"Las Colinas"},
{2749.9,1548.99,-89.0839,2923.39,1937.25,110.916,"Sobell Rail Yards"},
{2011.94,2202.76,-89.0839,2237.4,2508.23,110.916,"The Emerald Isle"},
{-208.57,2123.01,-7.62939e-006,114.033,2337.18,200.0,"El Castillo del Diablo"},
{-2741.07,458.411,-7.62939e-005,-2533.04,793.411,200.0,"Santa Flora"},
{2703.58,-2126.9,-89.0839,2959.35,-1852.87,110.916,"Playa del Seville"},
{926.922,-1577.59,-89.0839,1370.85,-1416.25,110.916,"Market"},
{-2593.44,54.722,0.0,-2411.22,458.411,200.0,"Queens"},
{1098.39,2243.23,-89.0839,1377.39,2507.23,110.916,"Pilson Intersection"},
{-1871.72,744.17,-6.10352e-005,-1701.3,1176.42,300.0,"Financial"},
{2121.4,2663.17,-89.0839,2498.21,2861.55,110.916,"Spinybed"},
{2437.39,1383.23,-89.0839,2624.4,1783.23,110.916,"Pilgrim"},
{964.391,1403.22,-89.084,1197.39,1726.22,110.916,"Blackfield"},
{-410.02,1403.34,-3.05176e-005,-137.969,1681.23,200.0,"'The Big Ear'"},
{580.794,-674.885,-9.53674e-006,861.085,-404.79,200.0,"Dillimore"},
{-1645.23,2498.52,0.0,-1372.14,2777.85,200.0,"El Quebrados"},
{-2533.04,1358.9,-4.57764e-005,-1996.66,1501.21,200.0,"Esplanade North"},
{-1499.89,-50.0963,-0.000106812,-1242.98,249.904,200.0,"Easter Bay Airport"},
{1414.07,-768.027,-89.0839,1667.61,-452.425,110.916,"Mulholland"},
{2747.74,-1498.62,-89.0839,2959.35,-1120.04,110.916,"East Beach"},
{-2030.12,-2174.89,-6.10352e-005,-1820.64,-1771.66,200.0,"Shady Creeks"},
{1072.66,-1416.25,-89.084,1370.85,-1130.85,110.916,"Market"},
{1997.22,596.349,-89.0839,2377.39,823.228,110.916,"Rockshore West"},
{1534.56,2583.23,-89.0839,1848.4,2863.23,110.916,"Prickle Pine"},
{-1794.92,-50.0963,-0.000106812,-1499.89,249.904,200.0,"Easter Basin"},
{-1166.97,-1856.03,0.0,-815.624,-1602.07,200.0,"Leafy Hollow"},
{1457.39,863.229,-89.0839,1777.4,1143.21,110.916,"LVA Freight Depot"},
{1117.4,2507.23,-89.0839,1534.56,2723.23,110.916,"Prickle Pine"},
{104.534,-220.137,2.38419e-007,349.607,152.236,200.0,"Blueberry"},
{-464.515,2217.68,0.0,-208.57,2580.36,200.0,"El Castillo del Diablo"},
{-2078.67,578.396,-7.62939e-005,-1499.89,744.267,200.0,"Downtown"},
{2537.39,676.549,-89.0839,2902.35,943.235,110.916,"Rockshore East"},
{-2616.4,1501.21,-3.05176e-005,-1996.66,1659.68,200.0,"San Fierro Bay"},
{-2741.07,793.411,-6.10352e-005,-2533.04,1268.41,200.0,"Paradiso"},
{2087.39,1203.23,-89.0839,2640.4,1383.23,110.916,"The Camel's Toe"},
{2162.39,2012.18,-89.0839,2685.16,2202.76,110.916,"Old Venturas Strip"},
{-2533.04,578.396,-7.62939e-005,-2274.17,968.369,200.0,"Juniper Hill"},
{-2533.04,968.369,-6.10352e-005,-2274.17,1358.9,200.0,"Juniper Hollow"},
{2237.4,2202.76,-89.0839,2536.43,2542.55,110.916,"Roca Escalante"},
{2685.16,1055.96,-89.0839,2749.9,2626.55,110.916,"Julius Thruway East"},
{647.712,-2173.29,-89.0839,930.221,-1804.21,110.916,"Verona Beach"},
{-2178.69,-599.884,-0.00012207,-1794.92,-324.114,200.0,"Foster Valley"},
{-901.129,2221.86,0.0,-592.09,2571.97,200.0,"Arco del Oeste"},
{-792.254,-698.555,-5.34058e-005,-452.404,-380.043,200.0,"Fallen Tree"},
{-968.772,1929.41,-3.05176e-005,-481.126,2155.26,200.0,"The Sherman Dam"},
{-1996.66,1358.9,-4.57764e-005,-1524.24,1592.51,200.0,"Esplanade North"},
{-1499.89,578.396,-79.6152,-1339.89,1274.26,20.3848,"Esplanade East"},
{-2411.22,-222.589,-0.000114441,-2173.04,265.243,200.0,"Garcia"},
{-2997.47,-1115.58,-47.9166,-2178.69,-971.913,576.083,"Mount Chiliad"},
{1119.51,119.526,-3.05176e-005,1451.4,493.323,200.0,"Montgomery"},
{2749.9,1937.25,-89.0839,2921.62,2669.79,110.916,"Creek"},
{-2178.69,-1771.66,-47.9166,-1936.12,-1250.97,576.083,"Mount Chiliad"},
{1249.62,-2394.33,-89.0839,1852.0,-2179.25,110.916,"Los Santos International"},
{72.6481,-2173.29,-89.0839,342.648,-1684.65,110.916,"Santa Maria Beach"},
{1463.9,-1150.87,-89.0839,1812.62,-768.027,110.916,"Mulholland Intersection"},
{-2324.94,-2584.29,-6.10352e-005,-1964.22,-2212.11,200.0,"Angel Pine"},
{37.0325,2337.18,-3.05176e-005,435.988,2677.9,200.0,"Verdant Meadows"},
{338.658,1228.51,0.0,664.308,1655.05,200.0,"Octane Springs"},
{2087.39,943.235,-89.0839,2623.18,1203.23,110.916,"Come-A-Lot"},
{1236.63,1883.11,-89.0839,1777.39,2142.86,110.916,"Redsands West"},
{342.648,-2173.29,-89.0838,647.712,-1684.65,110.916,"Santa Maria Beach"},
{1249.62,-2179.25,-89.0839,1692.62,-1842.27,110.916,"Verdant Bluffs"},
{1236.63,1203.28,-89.0839,1457.37,1883.11,110.916,"Las Venturas Airport"},
{-594.191,-1648.55,0.0,-187.7,-1276.6,200.0,"Flint Range"},
{930.221,-2488.42,-89.0839,1249.62,-2006.78,110.916,"Verdant Bluffs"},
{2160.22,-149.004,0.0,2576.92,228.322,200.0,"Palomino Creek"},
{2373.77,-2697.09,-89.0837,2809.22,-2330.46,110.916,"Ocean Docks"},
{-1209.67,-1317.1,114.981,-908.161,-787.391,251.981,"The Farm"},
{-1213.91,-50.096,-4.57764e-005,-947.98,578.396,200.0,"Easter Bay Airport"},
{337.244,710.84,-115.239,860.554,1031.71,203.761,"Hunter Quarry"},
{883.308,1726.22,-89.0839,1098.31,2507.23,110.916,"Whitewood Estates"},
{-2274.17,744.17,-6.10352e-005,-1982.32,1358.9,200.0,"Calton Heights"},
{-1794.92,249.904,-9.15527e-005,-1242.98,578.396,200.0,"Easter Basin"},
{-321.744,-2224.43,-89.0839,44.6147,-1724.43,110.916,"Los Santos Inlet"},
{-2173.04,-222.589,-0.000106812,-1794.92,265.243,200.0,"Doherty"},
{-376.233,826.326,-3.05176e-005,123.717,1220.44,200.0,"Fort Carson"},
{-2178.69,-1115.58,0.0,-1794.92,-599.884,200.0,"Foster Valley"},
{-2994.49,-222.589,-0.000106812,-2593.44,277.411,200.0,"Ocean Flats"},
{508.189,-139.259,0.0,1306.66,119.526,200.0,"Fern Ridge"},
{-2741.07,2175.15,0.0,-2353.17,2722.79,200.0,"Bayside"},
{1457.37,1203.28,-89.0839,1777.39,1883.11,110.916,"Las Venturas Airport"},
{-319.676,-220.137,0.0,104.534,293.324,200.0,"Blueberry Acres"},
{-2994.49,458.411,-6.10352e-005,-2741.07,1339.61,200.0,"Palisades"},
{-91.586,1655.05,-50.0,421.234,2123.01,250.0,"Restricted Area"},
{2285.37,-768.027,0.0,2770.59,-269.74,200.0,"North Rock"},
{1382.73,-2730.88,-89.0839,2201.82,-2394.33,110.916,"Los Santos International"},
{-2994.49,-811.276,0.0,-2178.69,-430.276,200.0,"Missionary Hill"},
{-2616.4,1659.68,-3.05176e-005,-1996.66,2175.15,200.0,"San Fierro Bay"},
{-1794.92,-730.118,-3.05176e-005,-1213.91,-50.0963,200.0,"Easter Bay Airport"},
{-947.98,-304.32,-1.14441e-005,-319.676,327.071,200.0,"The Panopticon"},
{-1820.64,-2643.68,-8.01086e-005,-1226.78,-1771.66,200.0,"Shady Creeks"},
{-1166.97,-2641.19,0.0,-321.744,-1856.03,200.0,"Back o Beyond"},
{-1213.91,596.349,-242.99,-480.539,1659.68,900.0,"Tierra Robada"},
{-2994.49,-2189.91,-47.9166,-2178.69,-1115.58,576.083,"Mount Chiliad"},
{-1213.91,-2892.97,-242.99,44.6147,-768.027,900.0,"Flint County"},
{-2997.47,-2892.97,-242.99,-1213.91,-1115.58,900.0,"Whetstone"},
{-480.539,596.349,-242.99,869.461,2993.87,900.0,"Bone County"},
{-2997.47,1659.68,-242.99,-480.539,2993.87,900.0,"Tierra Robada"},
{-2997.47,-1115.58,-242.99,-1213.91,1659.68,900.0,"San Fierro"},
{869.461,596.349,-242.99,2997.06,2993.87,900.0,"Las Venturas"},
{-1213.91,-768.027,-242.99,2997.06,596.349,900.0,"Red County"},
{44.6147,-2892.97,-242.99,2997.06,-768.027,900.0,"Los Santos"},
}
data.streets={
    {2343,-1659,2475,-1659,13,13,"Grove Street"},
    {2489,-1668,2495,-1668,13,23,"Grove Street"},
}
function data.loadStreets()
    data.roadCells,data.empty={},{}
    local f=io.open(DATA_FILE:gsub('world%.bin$','streets.tsv'),'r')
    if not f then return end
    for line in f:lines() do
        local q={}
        for v in line:gmatch('[^\t]+') do q[#q+1]=v end
        if #q==7 then
            local ok=true
            for j=1,6 do q[j]=tonumber(q[j]);ok=ok and q[j] and math.abs(q[j])<20000 end
            if ok and math.abs(q[1]-q[3])<500 and math.abs(q[2]-q[4])<500 and q[6]>0 and q[6]<=60 and #q[7]<=90 then data.streets[#data.streets+1]=q end
        end
    end
    f:close()
    for _,q in ipairs(data.streets) do
        for i=math.floor((math.min(q[1],q[3])-q[6])/100),math.floor((math.max(q[1],q[3])+q[6])/100) do
            for j=math.floor((math.min(q[2],q[4])-q[6])/100),math.floor((math.max(q[2],q[4])+q[6])/100) do
                local key=i*1000+j
                local cell=data.roadCells[key] or {}
                cell[#cell+1]=q
                data.roadCells[key]=cell
            end
        end
    end
end
function data.address(x,y,z)
    local district,street,best=nil,nil,math.huge
    for _,q in ipairs(data.districts) do
        if x>=q[1] and x<q[4] and y>=q[2] and y<q[5] and z>=q[3] and z<q[6] then
            district=q[7];break
        end
    end
    for _,q in ipairs(data.roadCells and data.roadCells[math.floor(x/100)*1000+math.floor(y/100)] or data.empty) do
        if math.abs(z-q[5])<6 then
            local dx,dy=q[3]-q[1],q[4]-q[2]
            local u,v=x-q[1],y-q[2]
            local t=clamp((u*dx+v*dy)/math.max(dx*dx+dy*dy,.001),0,1)
            local d=(u-dx*t)^2+(v-dy*t)^2
            if d<=q[6]^2 and d<best then street,best=q[7],d end
        end
    end
    return district or 'San Andreas',street
end
function data.caption(dl,right,bottom)
    local x,y,z=playerPos()
    if not x then return end
    local now=os.clock()
    if not data.nextAddress or now>=data.nextAddress then
        data.nextAddress=now+.2
        data.district,data.street=data.address(x,y,z)
    end
    local scale=fonts.scale
    local function row(str,offset,font,alpha)
        if font then imgui.PushFont(font) end
        local sz=imgui.CalcTextSize(str)
        local u,v=math.floor(right-18*scale-sz.x),math.floor(bottom-offset*scale-sz.y)
        A.x,A.y=u+scale,v+scale
        lib.ImDrawList_AddText(dl,A,U32(7,12,22,175),str,nil)
        A.x,A.y=u,v
        lib.ImDrawList_AddText(dl,A,U32(255,255,255,alpha),str,nil)
        if font then imgui.PopFont() end
    end
    row(data.district,data.street and 34 or 14,fonts.title,214)
    if data.street then row(data.street,13,nil,190) end
end
function data.useAtlas(p)
    return data.atlas~=nil and p.yaw==0 and p.tilt==90 and p.ppm<=math.max(.4,wholePpm(p.w,p.h)*1.6)
end
function data.flat(dl,p,x0,y0,radius)
    local tint=data.light/32
    local gain=settings.nightBrightness/100
    local function channel(v) return math.floor(255+(v*gain-255)*tint) end
    local col=U32(channel(73),channel(91),channel(129))
    local sz=6400*p.ppm
    A.x,A.y=x0,y0
    B.x,B.y=x0+p.w,y0+p.h
    lib.ImDrawList_AddRectFilled(dl,A,B,U32(math.floor(channel(73)*116/255),math.floor(channel(91)*149/255),math.floor(channel(129)*165/255)),radius or 0,15)
    A.x,A.y=x0+p.w/2-p.x*p.ppm-sz/2,y0+p.h/2+p.y*p.ppm-sz/2
    B.x,B.y=A.x+sz,A.y+sz
    lib.ImDrawList_AddImage(dl,ffi.cast('void*',data.atlas),A,B,UV0,UV1,col)
end



-------------------------------------------------------------------------------
-- Список мест слева сверху: виды, переключение мест одного вида стрелками, свои метки
-------------------------------------------------------------------------------
;(function()
local PL = data.poi
PL.scroll, PL.kind = 0, nil
local nameBuf, nameFor, nameText = nil, nil, nil

function PL.isTyping() return PL.typing and shouldShow() end

-- порядок: от ближайшего к игроку
local function order(cat)
    local t = {}
    for _, p in ipairs(PL.list) do if p.cat == cat then t[#t + 1] = p end end
    for _, b in ipairs(PL.live) do if b.cat == cat then t[#t + 1] = b end end
    local px, py = playerPos()
    if not px then px, py = view.x, view.y end
    local function d(p) return (p.x - px) ^ 2 + (p.y - py) ^ 2 end
    table.sort(t, function(a, b) return d(a) < d(b) end)
    return t
end
local function rev() return PL.ver * 1000000 + PL.liveVer end
local function flyTo(p)
    local z = p.z or groundZ(p.x, p.y)
    PL.fly = { t = os.clock(), x = view.x, y = view.y, z = view.z, ppm = view.ppm, x1 = p.x, y1 = p.y, z1 = z, ppm1 = math.max(view.ppm, 1.8) }
end
PL.flyTo = flyTo
function PL.flyStep(stop)
    local f = PL.fly
    if not f then return end
    if stop then PL.fly = nil; return end
    local k = clamp((os.clock() - f.t) / 0.4, 0, 1)
    k = k * k * (3 - 2 * k)
    view.x, view.y, view.z = f.x + (f.x1 - f.x) * k, f.y + (f.y1 - f.y) * k, f.z + (f.z1 - f.z) * k
    view.ppm = f.ppm * (f.ppm1 / f.ppm) ^ k
    if k >= 1 then PL.fly = nil end
end
function PL.refresh()
    if not PL.kind then PL.order = nil; return end
    if PL.order and PL.orderVer == rev() then return end
    local old = PL.sel
    PL.order, PL.orderVer = order(PL.kind), rev()
    PL.sel, PL.index = nil, 0
    for i, p in ipairs(PL.order) do if p == old then PL.sel, PL.index = p, i end end
end
function PL.pick(cat)
    if PL.kind ~= cat then PL.sel = nil end
    PL.kind, PL.order = cat, nil
    PL.refresh()
    PL.reveal = true
end
function PL.step(d)
    PL.refresh()
    local n = PL.order and #PL.order or 0
    if n == 0 then return end
    local i = PL.index or 0
    if i == 0 then i = d > 0 and 1 or n else i = (i - 1 + d) % n + 1 end
    PL.index, PL.sel = i, PL.order[i]
    flyTo(PL.sel)
end
-- ближайшее к игроку место вида: выбрать и проложить маршрут
function PL.nearest(cat)
    PL.kind, PL.sel, PL.order = cat, nil, nil   -- игрок мог уехать: порядок считается заново
    PL.refresh()
    local p = PL.order and PL.order[1]
    if not p then return end
    PL.index, PL.sel, PL.reveal = 1, p, true
    flyTo(p)
    setWaypoint(p.x, p.y)
    return p
end
PL.nearBtn = {}
function PL.newMine(x, y)
    local p = PL.addMine(x, y)
    PL.kind, PL.sel, PL.order = 'mine', p, nil
    PL.refresh()
    settings.legend, PL.reveal = true, true
    return p
end
-- щелчок по значку на карте
function PL.choose(it)
    PL.kind, PL.sel, PL.order = it.cat, it, nil
    PL.refresh()
    PL.fly = nil
    settings.legend, PL.reveal = true, true
end
function PL.clickMap(mx, my)
    local best, bestD
    for _, it in ipairs(PL.hits or {}) do
        local d = (it.hx - mx) ^ 2 + (it.hy - my) ^ 2
        if d <= (it.hr + 3 * fonts.scale) ^ 2 and (not best or d < bestD) then best, bestD = it, d end
    end
    if best then PL.choose(best) end
    return best
end
-- виды, которые есть на этом сервере
local function shown()
    if PL.shownVer ~= rev() then
        local n = {}
        for _, p in ipairs(PL.list) do n[p.cat] = (n[p.cat] or 0) + 1 end
        for _, b in ipairs(PL.live) do n[b.cat] = (n[b.cat] or 0) + 1 end
        PL.shown, PL.shownVer = {}, rev()
        local last = ''
        for _, c in ipairs(PL.cats) do
            if n[c[1]] or c[1] == 'mine' then
                local g = PL.groupOf(c[1])
                PL.shown[#PL.shown + 1] = { cat = PL.cat[c[1]], n = n[c[1]] or 0, off = PL.hides(c[1]), group = g, head = g ~= last and g or nil, top = g ~= last and 24 or 0 }
                last = g
            end
        end
    end
    return PL.shown
end
PL.rows = shown
-- скрыть или вернуть сразу несколько видов: группу или всё
local function groupOff(g)
    local any = false
    for _, r in ipairs(shown()) do if (g == 'all' or r.group == g) and r.cat.id ~= 'mine' then if not r.off then return false end any = true end end
    return any
end
local function toggleGroup(g)
    local off = groupOff(g)
    local t = {}
    for _, r in ipairs(shown()) do if (g == 'all' or r.group == g) and r.cat.id ~= 'mine' and r.off == off then t[#t + 1] = r.cat.id end end
    for _, id in ipairs(t) do PL.toggleCat(id) end
end
PL.eyes = {}
function PL.keys()
    if not settings.legend then return end
    local dv = (keyPressed(vk.VK_DOWN) and 1 or 0) - (keyPressed(vk.VK_UP) and 1 or 0)
    local dh = (keyPressed(vk.VK_RIGHT) and 1 or 0) - (keyPressed(vk.VK_LEFT) and 1 or 0)
    local t = shown()
    if dv ~= 0 then
        local at = 0
        for i, r in ipairs(t) do if r.cat.id == PL.kind then at = i end end
        at = at == 0 and (dv > 0 and 1 or #t) or (at - 1 + dv) % #t + 1
        PL.pick(t[at].cat.id)
    end
    if dh ~= 0 then
        if not PL.kind then
            for _, r in ipairs(t) do if r.n > 0 then PL.pick(r.cat.id); break end end
        end
        PL.step(dh)
    end
end

local function fit(str, width)
    if imgui.CalcTextSize(str).x <= width then return str end
    while #str > 0 and imgui.CalcTextSize(str .. '...').x > width do str = str:gsub('[%z\1-\127\192-\255][\128-\191]*$', '') end
    return str .. '...'
end
-- кириллица, пришедшая из окна игры байтами CP1251
local function fixInput(s)
    return (s:gsub('\195([\128-\191])', function(c)
        local u = 0x410 + c:byte() - 0x80
        return string.char(0xC0 + math.floor(u / 64), 0x80 + u % 64)
    end):gsub('\194\168', '\208\129'):gsub('\194\184', '\209\145'):gsub('[\t\r\n]', ' '))
end
PL.fixInput = fixInput

-- выбранное место на карте: кольцо и подпись
function PL.drawSelected(dl, p, cx0, cy0)
    local it = PL.sel
    if not it or not settings.legend or not settings.places then return end
    local s = fonts.scale
    local gx, gy = worldToCanvas(p, it.x, it.y, it.z or groundZ(it.x, it.y))
    gx, gy = gx + cx0, gy + cy0
    local r = 12 * s
    local cy = gy - 9 * s - r
    local col = U32(it.rgb[1], it.rgb[2], it.rgb[3])
    local pulse = os.clock() % 1.4 / 1.4
    A.x, A.y = gx, cy
    lib.ImDrawList_AddCircleFilled(dl, A, r + 12 * s * pulse, U32(255, 255, 255, math.floor(90 * (1 - pulse))), 32)
    A.x, A.y, B.x, B.y = gx, gy, gx, cy + r
    lib.ImDrawList_AddLine(dl, A, B, C_WHITE, 2 * s)
    A.x, A.y = gx, cy
    lib.ImDrawList_AddCircleFilled(dl, A, r + 2 * s, C_WHITE, 28)
    lib.ImDrawList_AddCircleFilled(dl, A, r, col, 28)
    radarIcons.draw(dl, it.glyph, gx, cy, r, C_WHITE, col)
    local size = imgui.CalcTextSize(it.name)
    local x, y = math.floor(gx - size.x / 2), math.floor(cy - r - size.y - 14 * s)
    A.x, A.y, B.x, B.y = x - 10 * s, y - 5 * s, x + size.x + 10 * s, y + size.y + 5 * s
    lib.ImDrawList_AddRectFilled(dl, A, B, U32(13, 18, 26, 225), 8 * s, 15)
    A.x, A.y = x, y
    lib.ImDrawList_AddText(dl, A, C_WHITE, it.name, nil)
end

function PL.draw(cx0, cy0, cw, ch)
    if PL.dirty and os.clock() - PL.dirty > 1.5 or #PL.notes > 0 then PL.flush() end
    PL.refresh()
    local s = fonts.scale
    local io = imgui.GetIO()
    -- карта закрывается по Esc раньше, чем клавиша отпущена, и для ImGui она оставалась зажатой:
    -- поле с названием из-за этого сразу сбрасывалось
    for key = 8, 254 do if io.KeysDown[key] and not isKeyDown(key) then io.KeysDown[key] = false end end
    local W, ROW, HEAD = 290, 31, 46
    local top = fullscreen and 40 or 12
    local ink, sub, skyBlue = U32(240, 244, 247), U32(161, 174, 191), U32(103, 177, 255)
    local field, hover, base = U32(46, 55, 68), U32(61, 73, 88), U32(16, 21, 28)
    local t = shown()
    local function extra(id)   -- высота раскрытой части
        if id ~= PL.kind then return 0 end
        if PL.sel then return id == 'mine' and 174 or 100 end
        return (PL.order and #PL.order > 0) and 44 or 0
    end
    local total = 0
    for _, r in ipairs(t) do total = total + r.top + ROW + extra(r.cat.id) end
    local target = settings.legend and 1 or 0   -- панель плавно уезжает вверх, под ней остаётся стрелка
    local k = PL.slide or target
    k = k + (target - k) * math.min(1, io.DeltaTime * 16)
    if math.abs(target - k) < 0.004 then k = target end
    PL.slide = k
    local open = k > 0
    local room = math.max(60, ch / s - top - 70 - HEAD - 46)
    local listH = math.min(total, room)
    local H = HEAD + listH + 46
    local TAB = 24

    imgui.SetCursorScreenPos(imgui.ImVec2(cx0 + 12 * s, cy0 + top * s))
    imgui.PushStyleVarVec2(lib.ImGuiStyleVar_WindowPadding, imgui.ImVec2(0, 0))
    imgui.BeginChild('##places', imgui.ImVec2(W * s, (H * k + TAB) * s), false, imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse)
    local dl = imgui.GetWindowDrawList()
    local x, y = cx0 + 12 * s, cy0 + top * s
    PL.rect = k > 0.5 and { x, y, x + W * s, y + (H * k + TAB) * s } or { x + (W / 2 - 34) * s, y, x + (W / 2 + 34) * s, y + (H * k + TAB) * s }
    local over = imgui.IsWindowHovered(1 + 32)   -- вместе с полем ввода и зажатыми кнопками
    local function box(l, tp, w, h, col, r)
        A.x, A.y = x + l * s, y + tp * s
        B.x, B.y = A.x + w * s, A.y + h * s
        lib.ImDrawList_AddRectFilled(dl, A, B, col, (r or 9) * s, 15)
    end
    local function text(l, tp, str, col, align, font)
        if font then imgui.PushFont(font) end
        local size = imgui.CalcTextSize(str)
        A.x, A.y = math.floor(x + l * s - size.x * (align or 0) + .5), math.floor(y + tp * s - size.y / 2 + .5)
        lib.ImDrawList_AddText(dl, A, col or ink, str, nil)
        if font then imgui.PopFont() end
    end
    local function hit(id, l, tp, w, h)
        imgui.SetCursorScreenPos(imgui.ImVec2(x + l * s, y + tp * s))
        local click = imgui.InvisibleButton('##pl_' .. id, imgui.ImVec2(w * s, h * s))
        return click, imgui.IsItemHovered()
    end
    local function button(id, l, tp, w, h, label, accent)
        local click, o = hit(id, l, tp, w, h)
        box(l, tp, w, h, accent and (o and U32(143, 201, 255) or skyBlue) or (o and hover or field), 8)
        text(l + w / 2, tp + h / 2, label, accent and base or ink, .5)
        return click
    end
    local function arrow(id, l, tp, dir)
        local click, o = hit(id, l, tp, 30, 30)
        box(l, tp, 30, 30, o and hover or field, 8)
        local mx, my = x + (l + 15) * s, y + (tp + 15) * s
        A.x, A.y, B.x, B.y, C.x, C.y = mx + 5 * dir * s, my, mx - 3.5 * dir * s, my - 6 * s, mx - 3.5 * dir * s, my + 6 * s
        lib.ImDrawList_AddTriangleFilled(dl, A, B, C, ink)
        return click
    end

    -- глаз: показать или скрыть на карте. Перечёркнут - скрыто
    local function eyeButton(key, l, tp, off)
        local click, o = hit('see_' .. key, l - 15, tp - 13, 30, 26)
        local cx, cy = x + l * s, y + tp * s
        PL.eyes[key] = { cx, cy }
        local col = o and skyBlue or off and U32(105, 117, 133) or U32(190, 201, 214)
        local w, h, px, pt, pb = 7.5 * s, 4.6 * s, nil, nil, nil
        for k = 0, 8 do
            local u = k / 4 - 1
            local qx, v = cx + u * w, (1 - u * u) * h
            if px then
                A.x, A.y, B.x, B.y = px, cy - pt, qx, cy - v
                lib.ImDrawList_AddLine(dl, A, B, col, 1.5 * s)
                A.x, A.y, B.x, B.y = px, cy + pt, qx, cy + v
                lib.ImDrawList_AddLine(dl, A, B, col, 1.5 * s)
            end
            px, pt = qx, v
        end
        A.x, A.y = cx, cy
        lib.ImDrawList_AddCircleFilled(dl, A, 2.1 * s, col, 12)
        if off then
            A.x, A.y, B.x, B.y = cx - 6 * s, cy + 6 * s, cx + 6 * s, cy - 6 * s
            lib.ImDrawList_AddLine(dl, A, B, col, 1.7 * s)
        end
        return click, o
    end
    -- прицел: маршрут к ближайшему
    local function nearButton(id, l, tp)
        local click, o = hit('near_' .. id, l - 13, tp - 13, 26, 26)
        local cx, cy = x + l * s, y + tp * s
        PL.nearBtn[id] = { cx, cy }
        local col = o and skyBlue or U32(190, 201, 214)
        A.x, A.y = cx, cy
        lib.ImDrawList_AddCircle(dl, A, 5 * s, col, 16, 1.5 * s)
        lib.ImDrawList_AddCircleFilled(dl, A, 1.6 * s, col, 10)
        for i = 0, 3 do
            local dx, dy = (i == 0 and 1 or i == 1 and -1 or 0) * s, (i == 2 and 1 or i == 3 and -1 or 0) * s
            A.x, A.y, B.x, B.y = cx + dx * 5, cy + dy * 5, cx + dx * 8, cy + dy * 8
            lib.ImDrawList_AddLine(dl, A, B, col, 1.5 * s)
        end
        return click, o
    end
    do  -- стрелка под панелью: скрыть или развернуть
        local click, o = hit('fold', W / 2 - 34, H * k, 68, TAB)
        if click then settings.legend = not settings.legend; saveSettings() end
        local tp, up = H * k, k > 0 and 8 or 0
        A.x, A.y, B.x, B.y = x + (W / 2 - 34) * s, y + (tp - up) * s, x + (W / 2 + 34) * s, y + (tp + TAB - 2) * s
        lib.ImDrawList_AddRectFilled(dl, A, B, o and U32(46, 55, 68, 245) or U32(13, 18, 26, 232), 9 * s, 15)
        local mx, my, d = x + W / 2 * s, y + (tp + 10.5) * s, settings.legend and -1 or 1
        A.x, A.y, B.x, B.y, C.x, C.y = mx, my + 4.5 * d * s, mx - 8 * s, my - 4 * d * s, mx + 8 * s, my - 4 * d * s
        lib.ImDrawList_AddTriangleFilled(dl, A, B, C, o and skyBlue or ink)
    end
    if open then
    y = y - H * (1 - k) * s
    box(0, 0, W, H, U32(13, 18, 26, 255), 13)
    text(14, PL.title ~= '' and 16 or 23, 'Места', ink)
    if PL.title ~= '' then text(14, 33, PL.title, sub, 0, fonts.mini) end
    end
    local typing, act = false, nil
    if open then
        if eyeButton('@all', W - 22, 23, groupOff('all')) then act = function() toggleGroup('all'); saveSettings() end end
        if over and io.MouseWheel ~= 0 then PL.scroll = PL.scroll - io.MouseWheel * ROW * 2 end
        if PL.reveal then   -- выбранный вид целиком виден в списке
            local at = 0
            for _, r in ipairs(t) do
                local h = r.top + ROW + extra(r.cat.id)
                if r.cat.id == PL.kind then
                    if at + h > PL.scroll + listH then PL.scroll = at + h - listH end
                    if at < PL.scroll then PL.scroll = at end
                end
                at = at + h
            end
            PL.reveal = nil
        end
        PL.scroll = clamp(PL.scroll, 0, math.max(0, total - listH))
        A.x, A.y, B.x, B.y = x, math.max(y + HEAD * s, cy0 + top * s), x + W * s, y + (HEAD + listH) * s
        imgui.PushClipRect(imgui.ImVec2(A.x, A.y), imgui.ImVec2(B.x, B.y), true)
        local at = HEAD - PL.scroll
        for _, r in ipairs(t) do
            local id, c = r.cat.id, r.cat
            local h = ROW + extra(id)
            if r.head then   -- заголовок группы
                if at + r.top > HEAD and at < HEAD + listH then
                    text(14, at + 14, r.head, sub, 0, fonts.mini)
                    if eyeButton('@' .. r.head, W - 22, at + 13, groupOff(r.head)) then act = function() toggleGroup(r.group); saveSettings() end end
                end
                at = at + r.top
            end
            if at + h > HEAD and at < HEAD + listH then
                local cur = id == PL.kind
                if cur then box(6, at + 1, W - 12, h - 2, U32(33, 44, 60, 235), 9) end
                -- значок вида: щелчок прячет или возвращает этот вид на карте
                local eye, eo = hit('eye_' .. id, 8, at, 32, ROW)
                local row, ro = hit('row_' .. id, 40, at, W - 106, ROW)
                if not cur and (ro or eo) then box(6, at + 1, W - 12, ROW - 2, U32(46, 55, 68, 150), 9) end
                local col = r.off and U32(62, 70, 82) or U32(c.rgb[1], c.rgb[2], c.rgb[3])
                A.x, A.y = x + 24 * s, y + (at + ROW / 2) * s
                lib.ImDrawList_AddCircleFilled(dl, A, 10 * s, col, 20)
                radarIcons.draw(dl, c.glyph, A.x, A.y, 10 * s, r.off and sub or C_WHITE, col)
                local near, no = false, false
                if r.n > 0 then near, no = nearButton(id, W - 50, at + ROW / 2) end
                if near then act = function() PL.nearest(id) end end
                ro = ro or no
                text(43, at + ROW / 2, no and 'Ближайшее' or c.title, no and skyBlue or r.off and sub or ink)
                local count = cur and (PL.index or 0) > 0 and (PL.index .. ' / ' .. r.n) or tostring(r.n)
                text(W - 68, at + ROW / 2, count, cur and skyBlue or sub, 1)
                local see, so = eyeButton(id, W - 22, at + ROW / 2, r.off)
                eye, eo = eye or see, eo or so
                if eye then act = function() PL.toggleCat(id); saveSettings() end end
                if row then act = function() if PL.kind ~= id then PL.pick(id) end; PL.step(1) end end
                if cur and extra(id) > 0 then
                    local p, q = PL.sel, at + ROW + 4
                    if arrow('prev', 12, q, -1) then act = function() PL.step(-1) end end
                    if arrow('next', W - 42, q, 1) then act = function() PL.step(1) end end
                    if p then
                        -- название правится у любой метки
                        if nameFor ~= p or (not PL.typing and nameText ~= p.name) then
                            nameBuf = nameBuf or imgui.new.char[64]()
                            ffi.fill(nameBuf, 64)
                            ffi.copy(nameBuf, PL.cut(p.name, 31))
                            nameFor, nameText = p, p.name
                        end
                        if PL.typing then box(45.5, q - 1.5, W - 91, 33, skyBlue, 10) end
                        imgui.SetCursorScreenPos(imgui.ImVec2(x + 47 * s, y + q * s))
                        imgui.PushStyleVarVec2(lib.ImGuiStyleVar_FramePadding, imgui.ImVec2(9 * s, math.max(2, (30 * s - imgui.GetFontSize()) / 2)))
                        imgui.PushItemWidth((W - 94) * s)
                        imgui.PushStyleColor(imgui.Col.FrameBg, imgui.ImVec4(0.18, 0.216, 0.267, 1))
                        if imgui.InputText('##pl_input', nameBuf, 63, lib.ImGuiInputTextFlags_AutoSelectAll) then
                            PL.rename(p, fixInput(ffi.string(nameBuf)))
                            nameText = p.name
                        end
                        typing = imgui.IsItemActive()
                        imgui.PopStyleColor(1)
                        imgui.PopStyleVar(1)
                        imgui.PopItemWidth()
                        if id == 'mine' then
                            for i, v in ipairs(PL.mineColors) do
                                local l = 12 + (i - 1) * 40
                                if hit('col' .. i, l, q + 38, 36, 28) then act = function() p.color = i; PL.style(p); PL.touch() end end
                                A.x, A.y = x + (l + 18) * s, y + (q + 52) * s
                                if i == p.color then lib.ImDrawList_AddCircleFilled(dl, A, 12 * s, C_WHITE, 24) end
                                lib.ImDrawList_AddCircleFilled(dl, A, 9.5 * s, U32(v[1], v[2], v[3]), 24)
                            end
                            for i, g in ipairs(PL.mineIcons) do
                                local l = 12 + (i - 1) * 40
                                local ic, io2 = hit('ico' .. i, l, q + 72, 36, 32)
                                if ic then act = function() p.icon = i; PL.style(p); PL.touch() end end
                                local bg = i == p.icon and U32(p.rgb[1], p.rgb[2], p.rgb[3]) or io2 and hover or field
                                box(l, q + 72, 36, 32, bg, 8)
                                radarIcons.draw(dl, g, x + (l + 18) * s, y + (q + 88) * s, 13 * s, C_WHITE, bg)
                            end
                        end
                        local b = q + (id == 'mine' and 112 or 38)
                        local half = (W - 32) / 2
                        local function drop()
                            local i = PL.index
                            PL.remove(p)
                            PL.sel = nil
                            PL.refresh()
                            if PL.order[1] then PL.index = math.min(i, #PL.order); PL.sel = PL.order[PL.index] end
                        end
                        local own = id == 'mine'
                        if button('route', 12, b, half, 32, 'Маршрут', true) then act = function() setWaypoint(p.x, p.y) end end
                        if own then   -- удаляются только свои метки
                            if button('drop', 20 + half, b, half, 32, 'Удалить') then act = drop end
                        elseif button('near', 20 + half, b, half, 32, 'Ближайшее') then act = function() PL.nearest(id) end end
                        local px, py = playerPos()
                        local note = px and math.floor(math.sqrt((p.x - px) ^ 2 + (p.y - py) ^ 2) + .5) .. ' м от вас' or ''
                        if p.live then note = note .. '  /  значок сервера' end
                        text(W / 2, b + 41, note, sub, .5, fonts.mini)
                    else text(W / 2, q + 15, 'Выберите стрелкой', sub, .5) end
                end
            end
            at = at + h
        end
        imgui.PopClipRect()
        if total > listH then   -- полоска прокрутки
            local h = listH * listH / total
            box(W - 5, HEAD + (listH - h) * PL.scroll / (total - listH), 3, h, U32(120, 134, 152, 200), 2)
        end
        if button('add', 10, HEAD + listH + 6, W - 20, 33, 'Добавить свою метку     M') then act = function() PL.newMine(view.x, view.y) end end
        if act then act() end   -- список меняется только после того, как нарисован
    end
    PL.typing = typing
    if typing then PL.typedAt = os.clock() end
    imgui.EndChild()
    imgui.PopStyleVar(1)
end
end)()

local function drawOverlay(dl, p, x0, y0, x1, y1)
    local s = fonts.scale
    -- компас
    local ccx, ccy = x1 - 28 * s, y0 + 28 * s
    A.x, A.y = ccx, ccy
    lib.ImDrawList_AddCircleFilled(dl, A, 17 * s, C_DARK, 24)
    local cs, sn, ct, st = projector(p)
    local nx, ny = -sn, -cs * st
    local l = math.sqrt(nx * nx + ny * ny)
    if l > 0.001 then nx, ny = nx / l, ny / l end
    A.x, A.y = ccx + nx * 12 * s, ccy + ny * 12 * s
    B.x, B.y = ccx - ny * 5 * s, ccy + nx * 5 * s
    C.x, C.y = ccx + ny * 5 * s, ccy - nx * 5 * s
    lib.ImDrawList_AddTriangleFilled(dl, A, B, C, C_MARK)
    A.x, A.y = ccx - nx * 12 * s, ccy - ny * 12 * s
    lib.ImDrawList_AddTriangleFilled(dl, A, C, B, C_WHITE)
    -- масштабная линейка
    local m = niceMeters(100 * s / p.ppm)
    local len = m * p.ppm
    A.x, A.y = x0 + 12 * s, y1 - 40 * s
    B.x, B.y = x0 + 32 * s + len, y1 - 10 * s
    lib.ImDrawList_AddRectFilled(dl, A, B, C_DARK, 6 * s, 15)
    A.x, A.y = x0 + 22 * s, y1 - 16 * s
    B.x, B.y = x0 + 22 * s + len, y1 - 16 * s
    lib.ImDrawList_AddLine(dl, A, B, C_WHITE, 2 * s)
    A.x, A.y = x0 + 22 * s, y1 - 37 * s
    lib.ImDrawList_AddText(dl, A, C_TEXT, m >= 1000 and (tostring(m / 1000) .. ' КМ') or (tostring(m) .. ' М'), nil)
end

-- имя клавиши для кнопки назначения
local KEY_NAMES = {
    [0x08] = 'BACKSPACE', [0x09] = 'TAB', [0x0D] = 'ENTER', [0x10] = 'SHIFT', [0x11] = 'CTRL', [0x12] = 'ALT',
    [0x14] = 'CAPS LOCK', [0x20] = 'ПРОБЕЛ', [0x21] = 'PAGE UP', [0x22] = 'PAGE DOWN', [0x23] = 'END', [0x24] = 'HOME',
    [0x25] = 'ВЛЕВО', [0x26] = 'ВВЕРХ', [0x27] = 'ВПРАВО', [0x28] = 'ВНИЗ', [0x2D] = 'INSERT', [0x2E] = 'DELETE',
    [0x04] = 'СКМ', [0x05] = 'МЫШЬ 4', [0x06] = 'МЫШЬ 5',
    [0xA0] = 'L SHIFT', [0xA1] = 'R SHIFT', [0xA2] = 'L CTRL', [0xA3] = 'R CTRL', [0xA4] = 'L ALT', [0xA5] = 'R ALT',
}
local function keyName(k)
    if KEY_NAMES[k] then return KEY_NAMES[k] end
    if (k >= 0x30 and k <= 0x39) or (k >= 0x41 and k <= 0x5A) then return string.char(k) end
    if k >= 0x60 and k <= 0x69 then return 'NUM ' .. (k - 0x60) end
    if k >= 0x70 and k <= 0x87 then return 'F' .. (k - 0x6F) end
    return string.format('КОД %d', k)
end

local ui = {tab=1, anim={}, waitKey=false, waitStart=0}

-- ожидание нажатия новой клавиши для автопилота
local function captureKey()
    if not ui.waitKey then return end
    if os.clock() - ui.waitStart < 0.25 then return end   -- не ловить сам щелчок по кнопке
    if isKeyDown(0x1B) then ui.waitKey = false; return end   -- ESC - отмена
    for k = 4, 0xFE do
        if k ~= 0x1B and k ~= 0x5B and k ~= 0x5C and isKeyDown(k) then
            settings.autopilotKey = k
            ui.waitKey = false
            saveSettings()
            return
        end
    end
end

local function drawPanel(cw,ch)
    local dl=imgui.GetWindowDrawList()
    local s=fonts.scale
    local origin=imgui.GetCursorScreenPos()
    local x,y=origin.x,origin.y
    local w=math.floor(imgui.GetContentRegionAvail().x/s)-2
    local half=(w-8)/2
    local ink,sub,skyBlue=U32(240,244,247),U32(161,174,191),U32(103,177,255)
    local surface,field,hover,base=U32(31,37,47),U32(46,55,68),U32(61,73,88),U32(16,21,28)
    local function box(l,t,width,h,col,r)
        A.x,A.y=x+l*s,y+t*s
        B.x,B.y=A.x+width*s,A.y+h*s
        lib.ImDrawList_AddRectFilled(dl,A,B,col,(r or 9)*s,15)
    end
    local function dot(l,t,r,col)
        A.x,A.y=x+l*s,y+t*s
        lib.ImDrawList_AddCircleFilled(dl,A,r*s,col,24)
    end
    local function line(l,t,u,v,col,weight)
        A.x,A.y,B.x,B.y=x+l*s,y+t*s,x+u*s,y+v*s
        lib.ImDrawList_AddLine(dl,A,B,col,(weight or 1.5)*s)
    end
    local function text(l,t,str,col,align,font)
        if font then imgui.PushFont(font) end
        local size=imgui.CalcTextSize(str)
        A.x,A.y=math.floor(x+l*s-size.x*(align or 0)+.5),math.floor(y+t*s-size.y/2+.5)
        lib.ImDrawList_AddText(dl,A,col or ink,str,nil)
        if font then imgui.PopFont() end
    end
    local function hit(id,l,t,width,h)
        imgui.SetCursorScreenPos(imgui.ImVec2(x+l*s,y+t*s))
        local click=imgui.InvisibleButton('##panel_'..id,imgui.ImVec2(width*s,h*s))
        return click,imgui.IsItemHovered(),imgui.IsItemActive()
    end
    local function button(id,l,t,width,h,label,accent)
        local click,over,held=hit(id,l,t,width,h)
        local col=accent and (held and U32(76,148,242) or over and U32(143,201,255) or skyBlue)
             or (held and U32(73,91,105) or over and hover or field)
        box(l,t,width,h,col,10)
        text(l+width/2,t+h/2,label,accent and base or ink,.5)
        return click
    end
    local function section(t,label)
        text(4,t,label,sub,0,fonts.mini)
    end
    local function toggle(t,label,k)
        local click,over=hit(k,4,t,w-8,36)
        if click then
            settings[k]=not settings[k]
            if k=='autopilot' and not settings[k] then apStop('автопилот выключен в настройках') end
            if k=='night' and not settings.night then data.light=0 end
            if k=='voice' and not settings.voice then data.voice.stop() end
            data.nextClock=0
            data.skyUpdate(data.sky.t)
            saveSettings()
        end
        local on=settings[k]
        if over then box(4,t+1,w-8,34,field) end
        text(15,t+18,label,ink)
        local f=ui.anim[k]
        local target=on and 1 or 0
        f=f and f+(target-f)*math.min(1,imgui.GetIO().DeltaTime*19) or target
        ui.anim[k]=f
        box(w-51,t+8,36,20,on and skyBlue or U32(78,89,106),10)
        dot(w-41+16*f,t+18,7,on and base or ink)
        return over
    end
    local function slider(t,label,k,lo,hi,fmt)
        local left,len=16,w-32
        local _,over,active=hit(k,left-5,t+23,len+10,23)
        if active then
            local u=clamp(((imgui.GetIO().MousePos.x-x)/s-left)/len,0,1)
            local n=k=='radarZoom' and 100 or k=='radarSize' and 20 or 1
            settings[k]=math.floor((lo+(hi-lo)*u)*n+.5)/n
            ui.pending=k
            if k=='voiceVolume' then data.voice.volume() end
        elseif ui.pending==k then saveSettings();ui.pending=nil end
        text(15,t+12,label)
        text(w-15,t+12,string.format(fmt,settings[k]),skyBlue,1)
        local f=(settings[k]-lo)/(hi-lo)
        box(left,t+32,len,5,field,3)
        if f>0 then box(left,t+32,len*f,5,skyBlue,3) end
        dot(left+len*f,t+34.5,(active or over) and 8 or 6.5,ink)
    end
    -- Знак карты и игровые часы
    box(1,4,36,36,skyBlue,11)
    line(8,27,16,15,base,2.4);line(16,15,23,26,base,2.4)
    line(19,20,23,14,base,2.4);line(23,14,30,27,base,2.4)
    line(8,28,30,28,base,2.2)
    text(48,21,'San Andreas',ink,0,fonts.title)
    box(w-77,8,76,28,surface,14)
    dot(w-63,22,3,skyBlue)
    text(w-32,22,data.clock or '--:--',ink,.5)
    box(0,56,w,42,surface,12)
    for i,label in ipairs({'Карта','Настройки'}) do
        local l=4+(i-1)*(w-8)/2
        local click,over=hit('tab'..i,l,60,(w-8)/2,34)
        if click and i~=ui.tab then
            ui.tab=i;ui.waitKey=false
            if ui.pending then saveSettings();ui.pending=nil end
        end
        if ui.tab==i or over then box(l,60,(w-8)/2,34,ui.tab==i and U32(36,61,94) or field,9) end
        text(l+(w-8)/4,77,label,ui.tab==i and skyBlue or sub,.5)
    end
    if ui.tab==2 then
        section(122,'ОСВЕЩЕНИЕ')
        local h=settings.night and 204 or 154
        box(0,139,w,h,surface,14)
        toggle(144,'По времени игры','night')
        local t=180
        if settings.night then
            slider(t,'Яркость ночью','nightBrightness',50,180,'%.0f%%')
            t=t+50
        end
        toggle(t,'Тени зданий','shadows')
        toggle(t+36,'Рассвет и закат','sunset')
        toggle(t+72,'Свет от фонарей','pools')
        t=t+138
        section(t,'КАРТА И РАДАР')
        box(0,t+17,w,186,surface,14)
        toggle(t+21,'Названия районов','labels')
        toggle(t+57,'Прямоугольный радар','wide')
        slider(t+97,'Масштаб радара','radarZoom',.5,2.5,'%.2fx')
        slider(t+147,'Размер рамки радара','radarSize',.6,2,'%.2fx')
        t=t+228
        local lost=#data.poi.hidden+#data.poi.gone
        section(t,'МЕСТА')
        box(0,t+17,w,lost>0 and 128 or 86,surface,14)
        toggle(t+21,'Места и список на карте','places')
        toggle(t+57,'Места на радаре','placesRadar')
        if lost>0 and button('unhide',10,t+97,w-20,36,'Вернуть скрытые и удалённые ('..lost..')') then data.poi.unhide() end
        t=t+(lost>0 and 170 or 128)
        section(t,'АВТОПИЛОТ')
        box(0,t+17,w,92,surface,14)
        if toggle(t+21,'Включить автопилот','autopilot') then
            imgui.BeginTooltip();imgui.PushTextWrapPos(270*s)
            imgui.Text('Проверьте, разрешён ли автопилот на вашем сервере.')
            imgui.PopTextWrapPos();imgui.EndTooltip()
        end
        if button('key',10,t+62,w-20,37,ui.waitKey and 'Нажмите клавишу  /  Esc' or ('Клавиша запуска     '..keyName(settings.autopilotKey))) then
            ui.waitKey=true;ui.waitStart=os.clock()
        end
        captureKey()
        if settings.autopilot and button('drive',0,t+120,w,42,ap.running and 'Остановить' or 'Начать поездку',true) then apToggle() end
        if ap.status~='' then
            imgui.SetCursorScreenPos(imgui.ImVec2(x+4*s,y+(t+(settings.autopilot and 172 or 119))*s))
            imgui.PushTextWrapPos(imgui.GetCursorPosX()+(w-8)*s)
            imgui.TextUnformatted(ap.status)
            imgui.PopTextWrapPos()
        end
        if settings.autopilot then
            -- озвучка поездки: наборы звуков из moonloader\autopilot_sounds
            local voice=data.voice
            if os.clock()>=voice.nextScan then voice.nextScan=os.clock()+2;pcall(voice.scan) end
            t=t+(ap.status~='' and 212 or 184)
            section(t,'ОЗВУЧКА ПОЕЗДКИ')
            box(0,t+17,w,settings.voice and 226 or 44,surface,14)
            toggle(t+21,'Включить озвучку','voice')
            if settings.voice then
                local pk=voice.current()
                if button('vprev',10,t+63,36,37,'<') then voice.select(-1);saveSettings();voice.play('start') end
                if button('vnext',w-46,t+63,36,37,'>') then voice.select(1);saveSettings();voice.play('start') end
                local name=pk and pk.name or 'Нет наборов'
                if imgui.CalcTextSize(name).x>(w-108)*s then
                    while #name>0 and imgui.CalcTextSize(name..'...').x>(w-108)*s do name=name:gsub('[%z\1-\127\192-\255][\128-\191]*$','') end
                    name=name..'...'
                end
                box(52,t+63,w-104,37,field,10)
                text(w/2,t+81.5,name,ink,.5)
                slider(t+106,'Громкость','voiceVolume',0,100,'%.0f%%')
                local q=(w-28)/2
                if button('vstart',10,t+160,q,37,'Начало') then voice.play('start') end
                if button('vfinish',18+q,t+160,q,37,'Конец') then voice.play('finish') end
                local note='Папка: moonloader/autopilot_sounds'
                if voice.err then note='Не удалось открыть звук'
                elseif not pk then note='Добавьте папку в autopilot_sounds'
                elseif #pk.start==0 and #pk.finish==0 then note='В папке нет файлов start и finish'
                elseif #pk.start==0 then note='Нет файла start'
                elseif #pk.finish==0 then note='Нет файла finish' end
                text(w/2,t+220,note,sub,.5,fonts.mini)
            end
            imgui.SetCursorScreenPos(imgui.ImVec2(x,y+(t+(settings.voice and 243 or 61))*s))
            imgui.Dummy(imgui.ImVec2(1,12*s))
        end
        return    end
    local wp=wholePpm(cw,ch)
    section(122,'НАВИГАЦИЯ')
    if button('here',0,139,half,41,'Где я') then local px,py,pz=playerPos();if px then centerOn(px,py,pz) end end
    if button('all',half+8,139,half,41,'Весь штат') then centerOn(0,0,0);view.yaw,view.tilt,view.ppm=0,90,wp end
    local mx,my=waypointPos()
    if button('pin',0,188,w,42,mx and 'Показать метку' or 'Поставить метку в центре',true) then
        if mx then centerOn(mx,my) else setWaypoint(view.x,view.y) end
    end
    section(255,'КАМЕРА')
    box(0,272,w,148,surface,14)
    local function step(t,id,label,value,a,b)
        text(15,t+17,label)
        text(w-117,t+17,value,skyBlue,1)
        if button(id..'a',w-99,t,40,34,a) then return -1 end
        if button(id..'b',w-51,t,40,34,b) then return 1 end
        return 0
    end
    local dz=step(281,'zoom','Масштаб',string.format('%.1fx',view.ppm/wp),'-','+')
    if dz~=0 then view.ppm=clamp(view.ppm*1.5^dz,wp*.85,MAX_PPM) end
    view.yaw=(view.yaw+15*step(329,'yaw','Поворот',string.format('%d°',math.floor(360-view.yaw+.5)%360),'Q','E'))%360
    view.tilt=clamp(view.tilt+10*step(377,'tilt','Наклон',string.format('%d°',math.floor(view.tilt+.5)),'S','W'),20,90)
    if button('top',0,429,half,38,'Вид сверху') then view.tilt=90 end
    if button('reset',half+8,429,half,38,'Сбросить вид') then view.yaw,view.tilt=DEFAULT_YAW,DEFAULT_TILT end
    if button('full',0,475,w,38,'На весь экран     F') then fullscreen=true end
    section(540,'УПРАВЛЕНИЕ')
    local function hint(t,label,keys)
        text(5,t,label,sub)
        text(w-6,t,keys,ink,1)
    end
    hint(563,'Поставить / снять метку','ПКМ  /  T')
    hint(586,'Масштаб','Колесо')
    hint(608,'Перемещение','ЛКМ')
    hint(631,'Изменить ракурс','Shift + ЛКМ')
    hint(653,'Игрок / весь штат','Home  /  End')
    hint(676,'Обзор штата','Удерживать Z')
    hint(699,'Сверху / сброс','3  /  R')
    hint(721,'Выбрать значок','ЛКМ')
    hint(744,'Своя метка под курсором','M')
    hint(766,'Список мест','Стрелки')
    hint(789,'Закрыть карту','Esc')
end


imgui.OnInitialize(function()
    local sw, sh = getScreenResolution()
    local scale = clamp(sh / 900, .8, 2.2)
    fonts.scale = scale
    local file = getFolderPath(0x14) .. '\\seguisb.ttf'
    if not doesFileExist(file) then file=getFolderPath(0x14) .. '\\trebucbd.ttf' end
    if doesFileExist(file) then
        local io = imgui.GetIO()
        fonts.ranges = imgui.new.ImWchar[11](0x20, 0xFF, 0x400, 0x52F, 0x2010, 0x2026, 0x2116, 0x2116, 0, 0, 0)   -- кириллица, тире, кавычки, №
        local ranges = fonts.ranges
        fonts.body = io.Fonts:AddFontFromFileTTF(file, math.floor(15 * scale), nil, ranges)
        fonts.mini = io.Fonts:AddFontFromFileTTF(file, math.max(10,math.floor(12*scale)), nil, ranges)
        fonts.title = io.Fonts:AddFontFromFileTTF(file, math.floor(22 * scale), nil, ranges)
    end
    local ok,atlas=pcall(imgui.CreateTextureFromFile,(DATA_FILE:gsub('world%.bin$','state.png')))
    if ok and atlas~=nil then data.atlas=atlas end
    local style = imgui.GetStyle()
    style.WindowRounding = 16 * scale
    style.ChildRounding = 10 * scale
    style.FrameRounding = 9 * scale
    style.WindowPadding = imgui.ImVec2(14 * scale, 14 * scale)
    style.ItemSpacing = imgui.ImVec2(8 * scale, 8 * scale)
    style.WindowBorderSize = 0
    style.ScrollbarSize=6*scale
    style.FrameBorderSize = 0
end)

pcall(ffi.cdef, 'typedef struct { uint32_t cbSize, flags; void *hCursor; int32_t x, y; } S3D_CURSORINFO; int __stdcall S3D_GetCursorInfo(S3D_CURSORINFO*) __asm__("GetCursorInfo");')
data.cursorInfo = ffi.new('S3D_CURSORINFO')
function data.systemCursor()
    local ci = data.cursorInfo
    ci.cbSize = ffi.sizeof(ci)
    local ok, r = pcall(ffi.C.S3D_GetCursorInfo, ci)
    return ok and r ~= 0 and bit.band(ci.flags, 1) ~= 0 and ci.hCursor ~= nil
end

imgui.OnFrame(shouldShow, function(self)
    local io = imgui.GetIO()
    -- one cursor only: mimgui's Windows cursor and the game's menu cursor used to fight and blink;
    -- the map does not ask for the system cursor and draws its own arrow on top (see the end of the frame)
    self.HideCursor = true
    local sw, sh = io.DisplaySize.x, io.DisplaySize.y
    local now = os.clock()
    local justOpened = (now - lastFrame) > 0.5
    lastFrame = now
    if not data.ok and not data.err then
        local ok, err = loadHeader()
        if not ok then data.err = err end
    end
    if fonts.body then imgui.PushFont(fonts.body) end

    -- фон на весь экран: оригинальная карта и подсказки игры не видны
    local bg = imgui.GetBackgroundDrawList()
    A.x, A.y, B.x, B.y = 0, 0, sw, sh
    lib.ImDrawList_AddRectFilledMultiColor(bg, A, B, C_BG_TOP, C_BG_TOP, C_BG_BOT, C_BG_BOT)

    local winX, winY, winW, winH
    if fullscreen then
        winX, winY, winW, winH = 0, 0, sw, sh
    else
        winW, winH = math.floor(sw * 0.94), math.floor(sh * 0.92)
        winX, winY = math.floor((sw - winW) / 2), math.floor((sh - winH) / 2)
    end
    imgui.SetNextWindowPos(imgui.ImVec2(winX, winY), imgui.Cond.Always)
    imgui.SetNextWindowSize(imgui.ImVec2(winW, winH), imgui.Cond.Always)
    imgui.PushStyleColor(imgui.Col.WindowBg, imgui.ImVec4(0.063, 0.082, 0.11, fullscreen and 0 or 1))
    imgui.PushStyleColor(imgui.Col.ChildBg, imgui.ImVec4(0, 0, 0, 0))
    imgui.PushStyleColor(imgui.Col.Button, imgui.ImVec4(0.27, 0.20, 0.33, 1))
    imgui.PushStyleColor(imgui.Col.ButtonHovered, imgui.ImVec4(0.38, 0.28, 0.44, 1))
    imgui.PushStyleColor(imgui.Col.ButtonActive, imgui.ImVec4(0.96, 0.72, 0.58, 1))
    imgui.PushStyleColor(imgui.Col.Text, imgui.ImVec4(0.96, 0.93, 0.96, 1))
    local flags = imgui.WindowFlags.NoTitleBar + imgui.WindowFlags.NoResize + imgui.WindowFlags.NoMove
        + imgui.WindowFlags.NoCollapse + imgui.WindowFlags.NoScrollbar + imgui.WindowFlags.NoScrollWithMouse
        + imgui.WindowFlags.NoSavedSettings
    if fullscreen then imgui.PushStyleVarVec2(lib.ImGuiStyleVar_WindowPadding, imgui.ImVec2(0, 0)) end
    imgui.Begin('##sa3dmap', nil, flags)
    if fullscreen then imgui.PopStyleVar(1) end

    local origin = imgui.GetCursorScreenPos()
    local avail = imgui.GetContentRegionAvail()
    local panelW = fullscreen and 0 or math.floor(340 * fonts.scale)
    local gap = fullscreen and 0 or math.floor(14 * fonts.scale)
    local cx0, cy0 = math.floor(origin.x), math.floor(origin.y)
    local cw, ch = math.floor(avail.x - panelW - gap), math.floor(avail.y)
    if cw < 64 then cw = 64 end
    if ch < 64 then ch = 64 end

    if justOpened then
        local x, y, z = playerPos()
        if x then centerOn(x, y, z) end
        if view.ppm < wholePpm(cw, ch) then view.ppm = 2.5 end
        shot.valid = false
    end

    imgui.SetCursorScreenPos(imgui.ImVec2(cx0, cy0))
    imgui.InvisibleButton('##mapcanvas', imgui.ImVec2(cw, ch))
    local hovered, active = imgui.IsItemHovered(), imgui.IsItemActive()
    do  -- мышь над списком мест: карта под ним не двигается и метку не ставит
        local r = data.poi.rect
        if r and settings.places and io.MousePos.x >= r[1] and io.MousePos.x < r[3] and io.MousePos.y >= r[2] and io.MousePos.y < r[4] then hovered = false end
    end
    handleInput(io, shot, hovered, active, cx0, cy0, cw, ch)

    -- заказ кадра на следующий Present
    request = { x = view.x, y = view.y, z = view.z, yaw = view.yaw, tilt = view.tilt, ppm = view.ppm, w = cw, h = ch }

    local flat = data.useAtlas(request)
    local mode = flat and 'atlas' or (view.yaw == 0 and '3d-north' or '3d')
    if data.lastMapMode ~= mode then
        data.lastMapMode = mode
        print(string.format('1.2 map=%s yaw=%.2f tilt=%.2f zones=%s',mode,view.yaw,view.tilt,tostring(next(zones) ~= nil)))
    end
    if flat then
        shot=request
        request=nil
        shot.valid,shot.flat=true,true
    elseif shot.flat then
        shot.valid=false
    end
    local dl = imgui.GetWindowDrawList()
    A.x, A.y, B.x, B.y = cx0, cy0, cx0 + cw, cy0 + ch
    lib.ImDrawList_PushClipRect(dl, A, B, true)
    local rounding = fullscreen and 0 or 12 * fonts.scale
    if shot.valid and not gpu.lost and (shot.flat or (not gpu.failed and gpu.rtTex~=nil)) and shot.w==cw and shot.h==ch then
        if shot.flat then data.flat(dl,shot,cx0,cy0,rounding) else
        lib.ImDrawList_AddImageRounded(dl, ffi.cast('void*', gpu.rtTex), A, B, UV0, UV1, C_WHITE, rounding, 15)
        end
        if shot.flat or not shot.zoned then drawZones(dl, shot, cx0, cy0) end
        data.decor(dl,shot,cx0,cy0)
        drawRouteMap(dl, shot, cx0, cy0)
        pcall(drawBlips, dl, shot, cx0, cy0, hovered)
        drawMarkers(dl, shot, cx0, cy0)
        pcall(data.poi.drawSelected, dl, shot, cx0, cy0)
        drawOverlay(dl, shot, cx0, cy0, cx0 + cw, cy0 + ch)
        data.caption(dl,cx0+cw,cy0+ch)
    else
        lib.ImDrawList_AddRectFilled(dl, A, B, U32(128, 174, 208), rounding, 15)
        local msg
        if data.err then msg = 'ОШИБКА: ' .. data.err
        elseif gpu.failed then msg = 'ОШИБКА ВИДЕОКАРТЫ: ' .. gpu.failed
        elseif not gpu.uploaded then msg = 'ЗАГРУЗКА КАРТЫ... ' .. math.floor(uploadProgress() * 100) .. ' %'
        else msg = 'ЗАГРУЗКА КАРТЫ...' end
        A.x, A.y = cx0 + cw / 2 - 150 * fonts.scale, cy0 + ch / 2 - 10 * fonts.scale
        lib.ImDrawList_AddText(dl, A, C_WHITE, msg, nil)
    end
    lib.ImDrawList_PopClipRect(dl)
    if settings.places then data.poi.draw(cx0, cy0, cw, ch) else data.poi.typing = false end

    if not fullscreen then
        imgui.SetCursorScreenPos(imgui.ImVec2(cx0 + cw + gap, cy0))
        imgui.BeginChild('##panel', imgui.ImVec2(panelW, ch), false, 0)
        drawPanel(cw, ch)
        imgui.EndChild()
    else
        A.x, A.y = 16 * fonts.scale, 12 * fonts.scale
        lib.ImDrawList_AddText(dl, A, C_ACCENT, 'F: ОКНО     ESC: НАЗАД', nil)
    end

    imgui.End()
    imgui.PopStyleColor(6)
    if fonts.body then imgui.PopFont() end

    -- our own steady mouse arrow. Не рисуем, если на экране уже есть курсор Windows
    -- (Аризона показывает свой, и курсоров было два)
    local mp = io.MousePos
    if mp.x > -1000 and not data.systemCursor() then
        local fg = lib.igGetForegroundDrawList()
        local s = fonts.scale
        local x, y = mp.x, mp.y
        A.x, A.y = x, y
        B.x, B.y = x, y + 19 * s
        C.x, C.y = x + 13 * s, y + 13.5 * s
        lib.ImDrawList_AddTriangleFilled(fg, A, B, C, C_WHITE)
        lib.ImDrawList_AddTriangle(fg, A, B, C, U32(30, 22, 40, 255), 1.6 * s)
    end
end)

-- /map3d - открыть или закрыть, /map3d off и on - вернуть обычную карту игры или нашу
function data.mapCommand(arg)
    arg = tostring(arg or ''):lower():match('^%s*(.-)%s*$')
    if arg == '' then
        if settings.map3d then cmdOpen = not cmdOpen
        else chat('[SA 3D Map] Карта выключена. Включить: /map3d on', -1) end
    elseif arg == 'on' or arg == 'off' then
        settings.map3d = arg == 'on'
        if not settings.map3d then cmdOpen = false end
        pcall(data.menuBack, settings.map3d)
        saveSettings()
        chat(settings.map3d and '[SA 3D Map] 3D-карта включена' or '[SA 3D Map] 3D-карта выключена, в меню обычная карта игры. Включить: /map3d on', -1)
    else chat('[SA 3D Map] /map3d - открыть карту, /map3d on - включить, /map3d off - выключить', -1) end
end
-- /radar3d off и on - обычный радар игры или наш
function data.radarCommand(arg)
    arg = tostring(arg or ''):lower():match('^%s*(.-)%s*$')
    if arg == 'off' then
        settings.radar3d = false
        removeRadarHook()
        radar.mapDrawn, radar.overlay, radar.status = false, false, 'off'
        radarIcons.frame = nil
        saveSettings()
        chat('[SA 3D Map] Новый радар выключен. Включить: /radar3d on', -1)
    elseif arg == 'on' then
        settings.radar3d = true
        saveSettings()
        radar.failed = nil
        if data.ok then pcall(installRadarHook) end
        chat(radar.hooked and '[SA 3D Map] Новый радар включён'
            or '[SA 3D Map] Не удалось включить радар: ' .. tostring(data.err or radar.status), -1)
    else chat('[SA 3D Map] /radar3d on - включить новый радар, /radar3d off - выключить', -1) end
end

function main()
    -- main() запущен повторно: загрузка и обработчики уже есть, остаётся только цикл
    data.runs = (data.runs or 0) + 1
    if data.runs > 1 and data.runs < 6 then print('[SA 3D Map] main restarted, run ' .. data.runs) end
    while data.ready do wait(-1) end    -- данные грузятся сразу: геометрия нужна и радару
    if not data.ok and not data.err then
        local ok, err = loadHeader()
        if not ok then data.err = err end
    end
    pcall(loadSettings)
    if settings.map3d then pcall(data.menuBack, true) end
    local okZ, errZ = pcall(data.arz.install)
    if not okZ then print('[SA 3D Map] Arizona map: ' .. tostring(errZ)) end
    data.loadFX()
    data.loadStreets()
    pcall(data.voice.scan)
    math.randomseed(os.time())
    data.updateClock(os.clock())
    local okR, errR = pcall(loadRoads)
    if not okR then road.err = tostring(errR) end
    if data.ok and settings.radar3d then
        local okH, errH = pcall(installRadarHook)
        if not okH then radar.status = 'ошибка: ' .. tostring(errH) end
    end
    if isSampLoaded and isSampLoaded() then
        hookZoneEvents()
        while not isSampAvailable() do wait(100) end
        sampRegisterChatCommand('map3d', data.mapCommand)
        sampRegisterChatCommand('radar3d', data.radarCommand)
        sampRegisterChatCommand('map3dinfo', function()
            chat(string.format('[SA 3D Map] menu page %d, data %s, shader %s, MSAA %dx, batches %d, triangles %d, error: %s',
                memory.getint8(MENU_PAGE_ADDR, false), tostring(data.ok), tostring(gpu.useShader), gpu.samples,
                stats.batches, stats.prims, tostring(data.err or gpu.failed)), -1)
            chat(string.format('[SA 3D Map] radar %s' .. (radar.viaBlips and ' via icons' or '') .. ' (ready %s, zoom %.2f, error %s), roads %s %s, route %s points',
                radar.status, tostring(radar.ready), settings.radarZoom, tostring(radar.failed), tostring(road.ok), tostring(road.err or ''), route and route.n or 0), -1)
            chat(string.format('[SA 3D Map] autopilot enabled %s, key %s, running %s, status: %s',
                tostring(settings.autopilot), keyName(settings.autopilotKey), tostring(ap.running), ap.status), -1)
        end)
    end
    data.ready = true
    while true do wait(-1) end
end
do
    local nextRoute, nextPrune = 0, 0
    data.perf = {}
    local lastServer = nil
    data.step = function()
        data.arz.step()
        data.holdStep()
        if ui.pending and not shouldShow() then saveSettings();ui.pending=nil end
        if cmdOpen and not isPauseMenuActive() and wasKeyPressed(vk.VK_ESCAPE)
            and os.clock() - (data.poi.typedAt or -9) > 0.4 then cmdOpen = false end
        local now = os.clock()
        -- просадки во время автопилота: в лог, сколько из кадра заняла карта (не чаще раза в 5 с)
        local pf = data.perf
        if ap.running and not isPauseMenuActive() and pf.t then
            local dt = now - pf.t
            pf.n, pf.sum = pf.n + 1, pf.sum + dt
            if dt > pf.worst then pf.worst, pf.main, pf.draw = dt, data.tMain or 0, data.tPresent or 0 end
            if now - pf.from > 5 then
                if pf.worst > 0.05 or pf.sum / pf.n > 0.025 then
                    print(string.format('autopilot frames: avg %.1f ms, worst %.0f ms (map logic %.0f, map drawing %.0f)',
                        pf.sum / pf.n * 1000, pf.worst * 1000, pf.main * 1000, pf.draw * 1000))
                end
                data.perf = { t = now, from = now, n = 0, sum = 0, worst = 0 }
            end
            data.perf.t = now
        else data.perf = { t = now, from = now, n = 0, sum = 0, worst = 0 } end
        data.lastPresent = data.tPresent
        data.tPresent = 0
        data.updateClock(now)
        local okP, errP = pcall(data.poi.tick, now)
        if not okP and not data.poi.bad then data.poi.bad = true; print('[SA 3D Map] places: ' .. tostring(errP)) end
        local okV, errV = pcall(data.voice.update)
        if not okV and not data.voice.bad then data.voice.bad = true; print('[SA 3D Map] voice: ' .. tostring(errV)) end
        data.routeStep()        if now >= nextPrune then
            nextPrune = now + 1
            -- server changed (address/port): start from a clean list
            if sampGetCurrentServerAddress then
                local okS, ip, port = pcall(sampGetCurrentServerAddress)
                if okS and ip then
                    local key = tostring(ip) .. ':' .. tostring(port)
                    if lastServer and key ~= lastServer then clearZones() end
                    lastServer = key
                end
            end
            -- not connected: no zones at all
            if sampGetGamestate then
                local okG, gs = pcall(sampGetGamestate)
                -- 0 none, 1 wait connect, 4 restarting, 5 disconnected (2 await join, 3 connected - keep)
                if okG and gs == 3 then syncZones()
                elseif okG and (gs == 0 or gs == 1 or gs == 4 or gs == 5) then clearZones() end
            end

        end
        if now >= nextRoute then
            nextRoute = now + 0.25
            local wx, wy = waypointPos()
            local px, py, pz = playerPos()
            local okI, interior = pcall(getActiveInterior)
            if wx and okI and interior and interior ~= 0 then road.job = nil
            else
                local ok, err = pcall(updateRoute, wx, wy, px, py, pz)
                if not ok then route = nil; road.err = tostring(err) end
            end
            if px then
                local okA, errA = pcall(apUpdate, px, py, pz)
                if not okA then apStop('ошибка: ' .. tostring(errA)) end
            end
        end
        -- клавиша автопилота: запуск / остановка (не во время набора в чате, диалогов и меню)
        if settings.autopilot and not ui.waitKey and not data.poi.isTyping() and settings.autopilotKey > 0 and wasKeyPressed(settings.autopilotKey)
            and not isPauseMenuActive() then
            local typing = false
            if sampIsChatInputActive then typing = sampIsChatInputActive() or sampIsDialogActive() end
            if isSampfuncsConsoleActive and isSampfuncsConsoleActive() then typing = true end
            if not typing then
                apToggle()
                if ap.status ~= '' then chat('[Автопилот] ' .. ap.status, 0x46A0FF) end
            end
        end
        data.tMain = os.clock() - now
    end
end

-- значки на радаре: отдельный кадр ImGui без окон и без курсора, только пока игра рисует радар
local RADAR_FRAME_COUNTER = ffi.cast('uint32_t*', 0xB7CB4C)
imgui.OnFrame(function()
    local fr = radarIcons.frame
    if not fr or not radarIcons.drawIm then return false end
    -- по времени, а не по счётчику кадров игры: с ModernCore он идёт с частотой физики (100 в секунду),
    -- а экран обновляется реже, и проверка "не старше кадра" то проходила, то нет - радар мигал
    local d = os.clock() - (fr.t or 0)
    return d >= 0 and d < 0.1 and not shouldShow() and not isPauseMenuActive()
end, function(self)
    self.HideCursor = true
    local ok, err = pcall(radarIcons.drawIm, imgui.GetBackgroundDrawList(), radarIcons.frame)
    if not ok and not radar.iconsErr then radar.iconsErr = tostring(err); print('[SA 3D Map] radar icons: ' .. radar.iconsErr) end
end)

addEventHandler('onD3DDeviceReset', function()
    shot.valid = false
    radar.ready = false
end)


