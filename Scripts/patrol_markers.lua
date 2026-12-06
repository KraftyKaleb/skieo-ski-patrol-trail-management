-- Snow sample markers in the world: one small coloured ball at every station of the runs (F10), so the places
-- the patrol reads can be seen on the run itself. Green: deep enough; amber: between the close and reopen depths;
-- red: thin; grey: no reading yet. They are plain actors with an engine shape mesh, removed on the next F10,
-- when the resort changes, or after a minute. Every step is guarded and logged: if this game build has no
-- shape mesh to use, nothing is placed and the log says why.
local Markers = {}

local placed = {}        -- {actor = ..., world = address}
local MESHES = {
    '/Engine/BasicShapes/Sphere.Sphere',
    '/Engine/BasicShapes/Cube.Cube',
    '/Engine/EngineMeshes/Sphere.Sphere',
    '/Engine/EditorMeshes/EditorSphere.EditorSphere',
}
local MATERIALS = {
    '/Engine/BasicShapes/BasicShapeMaterial.BasicShapeMaterial',
    '/Engine/EngineMaterials/DefaultMaterial.DefaultMaterial',
}

local function valid(o)
    if o == nil then return false end
    local ok, result = pcall(function() return o:IsValid() end)
    return ok and result == true
end

local function find_asset(paths)
    for _, path in ipairs(paths) do
        local ok, obj = pcall(StaticFindObject, path)
        if ok and valid(obj) then return obj, path end
        if type(LoadAsset) == 'function' then
            pcall(LoadAsset, path)
            ok, obj = pcall(StaticFindObject, path)
            if ok and valid(obj) then return obj, path end
        end
    end
    return nil
end

-- Forget the markers of another resort without touching them (their world may be gone).
function Markers.forget() placed = {} end

function Markers.clear(world_address)
    local n = 0
    for _, m in ipairs(placed) do
        if m.world == world_address and valid(m.actor) then
            pcall(function() m.actor:K2_DestroyActor() end)
            n = n + 1
        end
    end
    placed = {}
    return n
end

-- stations: list of {x, y, z, total (cm or false)}; returns how many were placed and a note for the log.
function Markers.show(world, world_address, stations, cfg, log)
    Markers.clear(world_address)
    if not (valid(world) and type(stations) == 'table') then return 0, 'no world' end
    local mesh, mesh_path = find_asset(MESHES)
    if not mesh then return 0, 'no engine shape mesh is available in this game build' end
    local class = StaticFindObject('/Script/Engine.StaticMeshActor')
    if not valid(class) then return 0, 'StaticMeshActor class not found' end
    local material = find_asset(MATERIALS)
    local count, failure = 0, nil
    for _, st in ipairs(stations) do
        if count >= 500 then break end
        local ok, err = pcall(function()
            local actor = world:SpawnActor(class, {X = st.x, Y = st.y, Z = st.z + 120}, {Pitch = 0, Yaw = 0, Roll = 0})
            if not valid(actor) then error('SpawnActor gave nothing') end
            local comp = actor.StaticMeshComponent
            pcall(function() comp:SetMobility(2) end)            -- movable: needed to set the mesh at run time
            comp:SetStaticMesh(mesh)
            pcall(function() actor:SetActorScale3D({X = 0.6, Y = 0.6, Z = 0.6}) end)
            pcall(function() comp:SetCollisionEnabled(0) end)
            if valid(material) then
                local color = {R = 0.5, G = 0.5, B = 0.5, A = 1}
                if st.total then
                    if st.total < cfg.thin_close_cm then color = {R = 1, G = 0.1, B = 0.1, A = 1}
                    elseif st.total < cfg.thin_open_cm then color = {R = 1, G = 0.75, B = 0.1, A = 1}
                    else color = {R = 0.1, G = 0.9, B = 0.2, A = 1} end
                end
                pcall(function()
                    comp:SetMaterial(0, material)
                    local dynamic = comp:CreateDynamicMaterialInstance(0, material, FName('None'))
                    if valid(dynamic) then
                        dynamic:SetVectorParameterValue(FName('Color'), color)
                        dynamic:SetVectorParameterValue(FName('BaseColor'), color)
                    end
                end)
            end
            placed[#placed + 1] = {actor = actor, world = world_address}
            count = count + 1
        end)
        if not ok then failure = tostring(err); break end
    end
    return count, count > 0 and ('mesh ' .. tostring(mesh_path) .. (material and ', coloured' or ', grey (no material)')) or failure
end

return Markers
