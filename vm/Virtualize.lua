-- vm/Virtualize.lua
--
-- The VM obfuscation pass. Scans the top-level chunk for eligible global
-- functions whose name begins with Config.VirtualizePrefix, compiles each to
-- bytecode, and replaces the function definition with an assignment of the form
--   NAME = <vm>(<serialized proto>)
-- A single interpreter definition is prepended to the chunk. Replacements and
-- the interpreter are emitted as RawStatement nodes (opaque Lua source), so the
-- later AST passes don't descend into them; the subsequent text passes
-- (numbers/strings/pool/minify) still obfuscate the emitted source.
--
-- Returns the (possibly) rewritten statement list. If nothing is virtualized,
-- the input is returned unchanged.

-- A top-level virtualized function has no enclosing proto, so the VM resolves
-- every free variable as a GLOBAL. That is wrong if the name is actually a
-- chunk-level local (an upvalue) — it would read nil. Detect any reference to a
-- chunk-local name anywhere in the function (conservatively, over a token scan
-- that also covers nested function bodies) so such functions stay native.
local function toksRefSet(toks, set)
    for _, t in ipairs(toks or {}) do
        if t.type == "IDENTIFIER" and set[t.value] then return true end
    end
    return false
end
local function stmtRefsSet(s, set)
    if toksRefSet(s.tokens, set) or toksRefSet(s.head, set) then return true end
    for _, fld in ipairs({ "vars", "values", "condition", "exps", "call" }) do
        if s[fld] and s[fld].tokens and toksRefSet(s[fld].tokens, set) then return true end
    end
    if s.body then for _, x in ipairs(s.body) do if stmtRefsSet(x, set) then return true end end end
    if s.clauses then
        for _, c in ipairs(s.clauses) do
            if c.condition and c.condition.tokens and toksRefSet(c.condition.tokens, set) then return true end
            if c.body then for _, x in ipairs(c.body) do if stmtRefsSet(x, set) then return true end end end
        end
    end
    if s.elseBody then for _, x in ipairs(s.elseBody) do if stmtRefsSet(x, set) then return true end end end
    return false
end
local function refsChunkLocal(funcNode, set)
    for _, s in ipairs(funcNode.body) do if stmtRefsSet(s, set) then return true end end
    return false
end

-- The assignment target for a function head, as source text, with `:` -> `.`
-- (so `function M:m(...)` assigns `M.m`). Names only (stops at `(`).
local function assignTargetFromHead(head)
    local parts = {}
    for _, t in ipairs(head) do
        if t.value == "(" then break end
        if t.type == "IDENTIFIER" then parts[#parts + 1] = t.value
        elseif t.type == "SYMBOL" and (t.value == "." or t.value == ":") then parts[#parts + 1] = "." end
    end
    return table.concat(parts)
end

function VirtualizeAST(body)
    local prefix = Config and Config.VirtualizePrefix or VirtualizePrefix
    local all = Config and Config.VirtualizeAll
    -- Optional exact-name allow-list: virtualize these functions by their (last
    -- field) name without requiring the `vm_` prefix rename. Config.VirtualizeNames
    -- may be an array {"foo","bar"} or a set {foo=true}.
    local names = {}
    local hasNames = false
    if Config and Config.VirtualizeNames then
        for k, v in pairs(Config.VirtualizeNames) do
            if type(k) == "number" then names[v] = true else names[k] = v end
            hasNames = true
        end
    end
    -- Nothing to do unless we have a prefix/name to match or all-mode is on.
    if not all and not hasNames and (not prefix or prefix == "") then return body end

    -- names declared `local` at the chunk's top level; a dotted/colon function
    -- whose base object is one of these can't be safely virtualized (the renamer
    -- would rewrite the base in the AST but not in our opaque replacement, and
    -- recursion would hit a nil global), so those stay native.
    -- `declaredLocals` tracks explicit `local x` declarations separately so
    -- forward-declared functions (`local f; function f() ... end`) also stay
    -- native instead of writing to a global while the renamer rewrites `f`.
    local chunkLocals = {}
    local declaredLocals = {}
    local function markDeclared(name)
        chunkLocals[name] = true
        declaredLocals[name] = true
    end
    for _, stmt in ipairs(body) do
        if stmt.type == "LocalStatement" and stmt.vars then
            local toks = stmt.vars.tokens or {}
            for i, tok in ipairs(toks) do
                if tok.type == "IDENTIFIER"
                    and not (toks[i - 1] and toks[i - 1].value == "<" and toks[i + 1] and toks[i + 1].value == ">") then
                    markDeclared(tok.value)
                end
            end
        elseif stmt.type == "GenericStatement" and stmt.tokens and stmt.tokens[1]
            and stmt.tokens[1].type == "KEYWORD" and stmt.tokens[1].value == "local" then
            local toks = stmt.tokens
            for i = 2, #toks do
                if toks[i].type == "SYMBOL" and toks[i].value == "=" then break end
                if toks[i].type == "KEYWORD" and toks[i].value == "function" then
                    if toks[i + 1] and toks[i + 1].type == "IDENTIFIER" then
                        chunkLocals[toks[i + 1].value] = true
                    end
                    break
                end
                if toks[i].type == "IDENTIFIER"
                    and not (toks[i - 1] and toks[i - 1].value == "<" and toks[i + 1] and toks[i + 1].value == ">") then
                    markDeclared(toks[i].value)
                end
            end
        elseif stmt.type == "FunctionStatement" and stmt.isLocal and stmt.head[1] then
            chunkLocals[stmt.head[1].value] = true
        end
    end

    local vmName = GenerateRandomName(VariableLength or 12)
    local perm = MakeOpcodePermutation()
    local keySeed = math.random(1, 255) -- per-build constant-encryption key
    VM_ACTIVE_PERM = perm -- compiler emits permuted opcodes while this is set
    local newBody = {}
    local count = 0

    for _, stmt in ipairs(body) do
        local h = stmt.type == "FunctionStatement" and analyzeHead(stmt.head) or nil
        local eligible = h
            and CanCompileFunction(stmt)
            -- all-mode virtualizes every eligible function; otherwise match the
            -- prefix or the exact-name allow-list
            and (all
                or (prefix and prefix ~= "" and h.name:sub(1, #prefix) == prefix)
                or names[h.name])
            -- dotted/colon only when the base object is a global (not a chunk local)
            and (not h.isDotted or not chunkLocals[h.base])
            -- non-dotted functions matching a prior `local name` declaration stay
            -- native so the renamer and assignment target cannot diverge
            and (h.isDotted or not declaredLocals[h.name])
            -- must not reference a chunk-level local (the VM would read it as a
            -- nil global); such functions stay native
            and not refsChunkLocal(stmt, chunkLocals)
        if eligible then
            -- Compile under pcall: any unsupported construct throws and we keep
            -- the original (native) function rather than emitting broken output.
            local ok, proto = pcall(CompileFunction, stmt)
            if ok then
                local blob = SerializeProto(proto, keySeed)
                local target
                if h.isDotted then
                    target = assignTargetFromHead(stmt.head) -- e.g. M.a.vm_foo
                elseif stmt.isLocal then
                    target = "local " .. h.name               -- local function f
                else
                    target = h.name                           -- global function f
                end
                newBody[#newBody + 1] = {
                    type = "RawStatement",
                    code = target .. "=" .. vmName .. "(" .. blob .. ")",
                }
                count = count + 1
            else
                newBody[#newBody + 1] = stmt
            end
        else
            newBody[#newBody + 1] = stmt
        end
    end

    VM_ACTIVE_PERM = nil

    if count > 0 then
        local interpSrc = GenerateInterpreter(vmName, perm, keySeed)
        -- Splice the interpreter in as real AST so the later AST passes (variable
        -- renaming, dead-code injection) obfuscate its internals too — not just
        -- the text passes. Falls back to an opaque RawStatement if the project
        -- parser cannot round-trip it, so this can never break the pipeline.
        local ok, interpAst = pcall(function() return Parse(Tokenize(interpSrc)) end)
        if ok and interpAst and interpAst.body and #interpAst.body > 0 then
            for i = #interpAst.body, 1, -1 do
                -- Tag the interpreter's top-level statement(s) so that, when
                -- Config.VMLightweight is set, dead-code injection and
                -- control-flow flattening can skip the interpreter's internals
                -- (the dominant runtime cost) without affecting user code.
                interpAst.body[i].vmInterp = true
                table.insert(newBody, 1, interpAst.body[i])
            end
        else
            table.insert(newBody, 1, { type = "RawStatement", code = interpSrc })
        end
    end
    return newBody
end
