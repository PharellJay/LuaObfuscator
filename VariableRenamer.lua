local PROTECTED_NAMES = {
    ["..."] = true, ["nil"] = true, ["true"] = true, ["false"] = true,
    ["and"] = true, ["or"] = true, ["not"] = true, ["function"] = true,
    ["in"] = true, ["repeat"] = true, ["until"] = true, ["while"] = true,
    ["for"] = true, ["do"] = true, ["end"] = true, ["if"] = true,
    ["then"] = true, ["else"] = true, ["elseif"] = true, ["return"] = true,
    ["break"] = true, ["local"] = true, ["goto"] = true,
}

-- Uses global GenerateRandomName from Utils.lua

-- Scope management
local function newScope()
    return { map = {}, names = {} } -- map: name -> obfuscated, names: array of original names
end

-- Add a variable to the current scope
local function addToScope(scope, name)
    if PROTECTED_NAMES[name] then return end
    if not scope.map[name] then
        scope.map[name] = GenerateRandomName(VariableLength)
        table.insert(scope.names, name)
    end
end

-- Always creates a new binding (for same-scope re-declaration: local x = 1; local x = 2)
local function addToScopeForce(scope, name)
    if PROTECTED_NAMES[name] then return end
    scope.map[name] = GenerateRandomName(VariableLength)
    table.insert(scope.names, name)
end

-- Find the obfuscated name for a variable, searching scope chain
local function findInScopes(scopeStack, name)
    for i = #scopeStack, 1, -1 do
        local mapped = scopeStack[i].map[name]
        if mapped then
            return mapped
        end
    end
    return nil
end

local function isSym(tok, v)
    return tok and tok.type == "SYMBOL" and tok.value == v
end

local function isKw(tok, v)
    return tok and tok.type == "KEYWORD" and tok.value == v
end

-- Returns true if tokens[i] is a Lua 5.4 variable attribute (<const> or <close>).
local function isLua54Attrib(tokens, i)
    local tok = tokens[i]
    if not tok or tok.type ~= "IDENTIFIER" then return false end
    if tok.value ~= "const" and tok.value ~= "close" then return false end
    return isSym(tokens[i - 1], "<") and isSym(tokens[i + 1], ">")
end

-- Returns true if tokens[i] is a non-variable identifier (field, method, table key, label, attribute).
local function isProtectedPosition(tokens, i, delimStack)
    local prev = tokens[i - 1]
    local nextTok = tokens[i + 1]

    -- Field access (`a.b`) or method call (`a:b`)
    if isSym(prev, ".") or isSym(prev, ":") then
        return true
    end

    -- Goto target (`goto lbl`) or label declaration (`::lbl::`)
    if isKw(prev, "goto") or isSym(prev, "::") then
        return true
    end

    -- Lua 5.4 attribute (`<const>` / `<close>`)
    if isLua54Attrib(tokens, i) then
        return true
    end

    -- Table constructor literal key (`{ key = val }`), only directly inside `{ ... }`
    if delimStack[#delimStack] == "{" and isSym(nextTok, "=") then
        if isSym(prev, "{") or isSym(prev, ",") or isSym(prev, ";") then
            return true
        end
    end

    return false
end

-- Helper: scan forward from `startIdx` (up to `toIdx`) to find matching closing `)`
local function findMatchingParen(tokens, startIdx, toIdx)
    local limit = toIdx or #tokens
    local depth = 0
    for i = startIdx, limit do
        if isSym(tokens[i], "(") then
            depth = depth + 1
        elseif isSym(tokens[i], ")") then
            depth = depth - 1
            if depth == 0 then return i end
        end
    end
    return limit
end

local BINOPS = {
    ["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["//"] = true,
    ["%"] = true, ["^"] = true, ["&"] = true, ["|"] = true, ["~"] = true,
    ["<<"] = true, [">>"] = true, [".."] = true, ["<"] = true, ["<="] = true,
    [">"] = true, [">="] = true, ["=="] = true, ["~="] = true,
}

local UNOPS = { ["-"] = true, ["#"] = true, ["~"] = true }

-- Grammar-accurate scan for the end of a Lua expression (or comma-separated explist)
-- inside an inline function token slice. Stops precisely at the next statement boundary
-- even when statements have no separating semicolon (e.g. `local dt = f(x) obj:m(dt)`).
local function findInlineExprEnd(tokens, startIdx, toIdx, allowComma)
    local paren, brace, bracket = 0, 0, 0
    local fnBlockStack = {} -- tracks blocks inside nested `function(...) ... end` expressions
    local expectOp = false  -- false: expecting operand/unop; true: just finished an operand

    local i = startIdx
    while i <= toIdx do
        local tok = tokens[i]

        -- Inside a nested `function(...) ... end` expression within the RHS
        if #fnBlockStack > 0 then
            if isSym(tok, "(") then paren = paren + 1
            elseif isSym(tok, ")") and paren > 0 then paren = paren - 1
            elseif isSym(tok, "{") then brace = brace + 1
            elseif isSym(tok, "}") and brace > 0 then brace = brace - 1
            elseif isSym(tok, "[") then bracket = bracket + 1
            elseif isSym(tok, "]") and bracket > 0 then bracket = bracket - 1
            elseif isKw(tok, "function") or isKw(tok, "if") or isKw(tok, "repeat") then
                fnBlockStack[#fnBlockStack + 1] = { expectDo = false }
            elseif isKw(tok, "while") or isKw(tok, "for") then
                fnBlockStack[#fnBlockStack + 1] = { expectDo = true }
            elseif isKw(tok, "do") then
                local top = fnBlockStack[#fnBlockStack]
                if top and top.expectDo then
                    top.expectDo = false
                else
                    fnBlockStack[#fnBlockStack + 1] = { expectDo = false }
                end
            elseif isKw(tok, "end") or isKw(tok, "until") then
                fnBlockStack[#fnBlockStack] = nil
                if #fnBlockStack == 0 then
                    expectOp = true
                end
            end
            i = i + 1

        -- Inside `( ... )`, `{ ... }`, `[ ... ]`
        elseif paren > 0 or brace > 0 or bracket > 0 then
            if isSym(tok, "(") then paren = paren + 1
            elseif isSym(tok, ")") then
                paren = paren - 1
                if paren == 0 and brace == 0 and bracket == 0 then expectOp = true end
            elseif isSym(tok, "{") then brace = brace + 1
            elseif isSym(tok, "}") then
                brace = brace - 1
                if paren == 0 and brace == 0 and bracket == 0 then expectOp = true end
            elseif isSym(tok, "[") then bracket = bracket + 1
            elseif isSym(tok, "]") then
                bracket = bracket - 1
                if paren == 0 and brace == 0 and bracket == 0 then expectOp = true end
            end
            i = i + 1

        -- Top-level of the expression / explist
        else
            if not expectOp then
                if tok.type == "NUMBER" or tok.type == "STRING" or tok.type == "IDENTIFIER"
                    or isKw(tok, "true") or isKw(tok, "false") or isKw(tok, "nil") or isSym(tok, "...") then
                    expectOp = true
                    i = i + 1
                elseif isKw(tok, "not") or (tok.type == "SYMBOL" and UNOPS[tok.value]) then
                    i = i + 1
                elseif isSym(tok, "(") then
                    paren = 1
                    i = i + 1
                elseif isSym(tok, "{") then
                    brace = 1
                    i = i + 1
                elseif isKw(tok, "function") then
                    fnBlockStack[1] = { expectDo = false }
                    i = i + 1
                else
                    return i - 1
                end
            else
                -- Operand finished: continue ONLY on binary operators, comma (if explist), or postfix chains
                if (tok.type == "SYMBOL" and BINOPS[tok.value]) or isKw(tok, "and") or isKw(tok, "or") then
                    expectOp = false
                    i = i + 1
                elseif allowComma and isSym(tok, ",") then
                    expectOp = false
                    i = i + 1
                elseif isSym(tok, ".") or isSym(tok, ":") then
                    -- Field/method name follows
                    if i + 1 <= toIdx and tokens[i + 1].type == "IDENTIFIER" then
                        i = i + 2
                    else
                        return i - 1
                    end
                elseif isSym(tok, "[") then
                    bracket = 1
                    i = i + 1
                elseif isSym(tok, "(") then
                    paren = 1
                    i = i + 1
                elseif isSym(tok, "{") then
                    brace = 1
                    i = i + 1
                elseif tok.type == "STRING" then
                    -- Call sugar `f "str"`
                    i = i + 1
                else
                    return i - 1
                end
            end
        end
    end

    return toIdx
end

-- Scope- and syntax-aware identifier renamer over a token slice.
-- Protects table keys, field/method names, labels, Lua 5.4 attributes, and
-- properly scopes inline anonymous functions (`function(...) ... end`) embedded in expressions.
local function renameTokenRange(tokens, fromIdx, toIdx, scopeStack)
    if not tokens or fromIdx > toIdx then return end

    local delimStack = {}
    local inlineScopes = {} -- entries: { kind = ..., expectDo = bool, delimDepth = int }
    local initialScopeDepth = #scopeStack

    local function pushInlineScope(kind, expectDo)
        local sc = newScope()
        table.insert(scopeStack, sc)
        local dDepth = #delimStack
        if kind == "function" then
            -- Isolate function body from any enclosing `{ ... }` table constructor
            -- so `; x = 2` inside `{ f = function() local x = 1; x = 2 end }` is not mistaken for a table key.
            delimStack[#delimStack + 1] = "fn"
        end
        table.insert(inlineScopes, { kind = kind, expectDo = expectDo == true, delimDepth = dDepth })
        return sc
    end

    local function popInlineScope()
        if #inlineScopes > 0 then
            local top = table.remove(inlineScopes)
            table.remove(scopeStack)
            if top.kind == "function" then
                while #delimStack > top.delimDepth do
                    delimStack[#delimStack] = nil
                end
            end
        end
    end

    local i = fromIdx
    while i <= toIdx do
        local tok = tokens[i]

        if isSym(tok, "{") or isSym(tok, "[") or isSym(tok, "(") then
            delimStack[#delimStack + 1] = tok.value
            i = i + 1

        elseif isSym(tok, "}") or isSym(tok, "]") or isSym(tok, ")") then
            if #delimStack > 0 and delimStack[#delimStack] ~= "fn" then
                delimStack[#delimStack] = nil
            end
            i = i + 1

        -- Inline anonymous function expression: `function(...) ... end`
        elseif isKw(tok, "function") and i + 1 <= toIdx and isSym(tokens[i + 1], "(") then
            local closeParen = findMatchingParen(tokens, i + 1, toIdx)
            local fnScope = pushInlineScope("function", false)
            for p = i + 2, closeParen - 1 do
                if tokens[p].type == "IDENTIFIER" then
                    addToScopeForce(fnScope, tokens[p].value)
                    local mapped = findInScopes(scopeStack, tokens[p].value)
                    if mapped then tokens[p].value = mapped end
                end
            end
            i = closeParen + 1

        -- Named function statement inside an inline function body: `function a.b:c(...) ... end`
        elseif #inlineScopes > 0 and isKw(tok, "function") then
            local parenIdx = nil
            local isColon = false
            for j = i + 1, toIdx do
                if isSym(tokens[j], "(") then parenIdx = j; break end
                if isSym(tokens[j], ":") then isColon = true end
            end
            if parenIdx then
                if parenIdx - 1 >= i + 1 then
                    renameTokenRange(tokens, i + 1, parenIdx - 1, scopeStack)
                end
                local closeParen = findMatchingParen(tokens, parenIdx, toIdx)
                local fnScope = pushInlineScope("function", false)
                if isColon then fnScope.map["self"] = "self" end
                for p = parenIdx + 1, closeParen - 1 do
                    if tokens[p].type == "IDENTIFIER" then
                        addToScopeForce(fnScope, tokens[p].value)
                        local mapped = findInScopes(scopeStack, tokens[p].value)
                        if mapped then tokens[p].value = mapped end
                    end
                end
                i = closeParen + 1
            else
                i = i + 1
            end

        -- Statements inside an inline anonymous function body
        elseif #inlineScopes > 0 and isKw(tok, "local") then
            if i + 2 <= toIdx and isKw(tokens[i + 1], "function") and tokens[i + 2].type == "IDENTIFIER" then
                local fname = tokens[i + 2].value
                addToScopeForce(scopeStack[#scopeStack], fname)
                local mapped = findInScopes(scopeStack, fname)
                if mapped then tokens[i + 2].value = mapped end
                if i + 3 <= toIdx and isSym(tokens[i + 3], "(") then
                    local closeParen = findMatchingParen(tokens, i + 3, toIdx)
                    local fnScope = pushInlineScope("function", false)
                    for p = i + 4, closeParen - 1 do
                        if tokens[p].type == "IDENTIFIER" then
                            addToScopeForce(fnScope, tokens[p].value)
                            local pm = findInScopes(scopeStack, tokens[p].value)
                            if pm then tokens[p].value = pm end
                        end
                    end
                    i = closeParen + 1
                else
                    i = i + 3
                end
            else
                -- Scan LHS: `local a [<const>], b [= ...]`
                local lhsNames = {}
                local j = i + 1
                while j <= toIdx do
                    if tokens[j].type == "IDENTIFIER" then
                        lhsNames[#lhsNames + 1] = j
                        j = j + 1
                        if j + 2 <= toIdx and isSym(tokens[j], "<") and isSym(tokens[j + 2], ">") then
                            j = j + 3
                        end
                        if j <= toIdx and isSym(tokens[j], ",") then
                            j = j + 1
                        else
                            break
                        end
                    else
                        break
                    end
                end
                if j <= toIdx and isSym(tokens[j], "=") then
                    -- Rename RHS in enclosing scope BEFORE declaring LHS bindings
                    local rhsEnd = findInlineExprEnd(tokens, j + 1, toIdx, true)
                    renameTokenRange(tokens, j + 1, rhsEnd, scopeStack)
                    for _, idx in ipairs(lhsNames) do
                        addToScopeForce(scopeStack[#scopeStack], tokens[idx].value)
                        local mapped = findInScopes(scopeStack, tokens[idx].value)
                        if mapped then tokens[idx].value = mapped end
                    end
                    i = rhsEnd + 1
                else
                    for _, idx in ipairs(lhsNames) do
                        addToScopeForce(scopeStack[#scopeStack], tokens[idx].value)
                        local mapped = findInScopes(scopeStack, tokens[idx].value)
                        if mapped then tokens[idx].value = mapped end
                    end
                    i = j
                end
            end

        elseif #inlineScopes > 0 and isKw(tok, "for") then
            -- Find matching `do` at depth 0
            local doIdx = nil
            local pDepth = 0
            for j = i + 1, toIdx do
                if isSym(tokens[j], "(") or isSym(tokens[j], "{") or isSym(tokens[j], "[") then pDepth = pDepth + 1
                elseif isSym(tokens[j], ")") or isSym(tokens[j], "}") or isSym(tokens[j], "]") then pDepth = pDepth - 1
                elseif pDepth == 0 and isKw(tokens[j], "do") then doIdx = j; break end
            end
            if doIdx then
                local sepIdx = nil
                for j = i + 1, doIdx - 1 do
                    if isSym(tokens[j], "=") or isKw(tokens[j], "in") then sepIdx = j; break end
                end
                if sepIdx then
                    -- Rename bounds / iterator expressions in enclosing scope first
                    renameTokenRange(tokens, sepIdx + 1, doIdx - 1, scopeStack)
                    local fScope = pushInlineScope("for", false)
                    for j = i + 1, sepIdx - 1 do
                        if tokens[j].type == "IDENTIFIER" then
                            addToScopeForce(fScope, tokens[j].value)
                            local mapped = findInScopes(scopeStack, tokens[j].value)
                            if mapped then tokens[j].value = mapped end
                        end
                    end
                    i = doIdx + 1
                else
                    pushInlineScope("for", false)
                    i = doIdx + 1
                end
            else
                i = i + 1
            end

        elseif #inlineScopes > 0 and isKw(tok, "while") then
            pushInlineScope("while", true)
            i = i + 1

        elseif #inlineScopes > 0 and isKw(tok, "if") then
            pushInlineScope("if", false)
            i = i + 1

        elseif #inlineScopes > 0 and isKw(tok, "elseif") then
            -- Close previous clause's locals and open fresh scope for elseif condition/body
            if inlineScopes[#inlineScopes] and inlineScopes[#inlineScopes].kind == "if" then
                scopeStack[#scopeStack] = newScope()
            end
            i = i + 1

        elseif #inlineScopes > 0 and isKw(tok, "else") then
            if inlineScopes[#inlineScopes] and inlineScopes[#inlineScopes].kind == "if" then
                scopeStack[#scopeStack] = newScope()
            end
            i = i + 1

        elseif #inlineScopes > 0 and isKw(tok, "do") then
            local top = inlineScopes[#inlineScopes]
            if top and top.expectDo then
                top.expectDo = false
            else
                pushInlineScope("block", false)
            end
            i = i + 1

        elseif #inlineScopes > 0 and isKw(tok, "repeat") then
            pushInlineScope("repeat", false)
            i = i + 1

        elseif #inlineScopes > 0 and isKw(tok, "until") then
            -- `until` condition executes inside the repeat scope; rename it, then pop.
            local condEnd = findInlineExprEnd(tokens, i + 1, toIdx, false)
            renameTokenRange(tokens, i + 1, condEnd, scopeStack)
            if inlineScopes[#inlineScopes] and inlineScopes[#inlineScopes].kind == "repeat" then
                popInlineScope()
            end
            i = condEnd + 1

        elseif #inlineScopes > 0 and isKw(tok, "end") then
            popInlineScope()
            i = i + 1

        elseif tok.type == "IDENTIFIER" then
            if not isProtectedPosition(tokens, i, delimStack) then
                local mapped = findInScopes(scopeStack, tok.value)
                if mapped then
                    tok.value = mapped
                end
            end
            i = i + 1
        else
            i = i + 1
        end
    end

    -- Safety unwind in case of unbalanced inline scopes
    while #scopeStack > initialScopeDepth do
        table.remove(scopeStack)
    end
end

local function renameTokens(tokens, scopeStack)
    if not tokens or #tokens == 0 then return end
    renameTokenRange(tokens, 1, #tokens, scopeStack)
end

-- Extract 'local' variable names from a LocalStatement (skipping Lua 5.4 <const>/<close> attributes)
local function collectLocalNames(node)
    local names = {}
    local tokens = node.vars and node.vars.tokens or {}
    for i, tok in ipairs(tokens) do
        if tok.type == "IDENTIFIER" and not isLua54Attrib(tokens, i) then
            table.insert(names, tok.value)
        end
    end
    return names
end

-- Extract parameter names from a FunctionStatement head
local function collectParamNames(headTokens)
    local names = {}
    local inParen = false
    for _, tok in ipairs(headTokens or {}) do
        if tok.type == "SYMBOL" and tok.value == "(" then
            inParen = true
        elseif tok.type == "SYMBOL" and tok.value == ")" then
            break
        elseif inParen and tok.type == "IDENTIFIER" then
            table.insert(names, tok.value)
        end
    end
    return names
end

-- Returns true if a FunctionStatement head defines a colon method (`function a:b(...)`)
local function isColonMethodHead(headTokens)
    for _, tok in ipairs(headTokens or {}) do
        if isSym(tok, "(") then break end
        if isSym(tok, ":") then return true end
    end
    return false
end

-- Extract variable names from ForStatement head (numeric for loop)
local function collectForVarNames(headTokens)
    local names = {}
    if headTokens and #headTokens > 0 and headTokens[1].type == "IDENTIFIER" then
        table.insert(names, headTokens[1].value)
    end
    return names
end

-- Extract variable names from ForInStatement vars
local function collectForInVarNames(vars)
    local names = {}
    for _, tok in ipairs((vars and vars.tokens) or {}) do
        if tok.type == "IDENTIFIER" then
            table.insert(names, tok.value)
        end
    end
    return names
end

-- Walk the AST and rename variables with scope awareness
local function walkAndRename(node, scopeStack)
    if not node then return end

    -- Array of statements (no type field)
    if type(node) == "table" and not node.type then
        -- Pre-scan for local function hoisting (Lua hoists local functions to block start)
        for _, stmt in ipairs(node) do
            if stmt.type == "FunctionStatement" and stmt.isLocal then
                for _, tok in ipairs(stmt.head or {}) do
                    if tok.type == "IDENTIFIER" then
                        addToScope(scopeStack[#scopeStack], tok.value)
                        break
                    end
                end
            end
        end
        for _, stmt in ipairs(node) do
            walkAndRename(stmt, scopeStack)
        end
        return
    end

    local t = node.type

    if t == "Chunk" then
        walkAndRename(node.body, scopeStack)

    elseif t == "GenericStatement" then
        local tokens = node.tokens
        if tokens and #tokens >= 2 and tokens[1].type == "KEYWORD" and tokens[1].value == "local" then
            local isLocalFunction = false
            for i = 2, #tokens do
                if tokens[i].type == "KEYWORD" and tokens[i].value == "function" then
                    isLocalFunction = true
                    break
                end
                if tokens[i].type == "IDENTIFIER" then break end
            end
            if isLocalFunction then
                renameTokens(tokens, scopeStack)
            else
                -- Find the top-level `=` (not inside `{ ... }`)
                local eqIdx = nil
                local depth = 0
                for i = 2, #tokens do
                    if isSym(tokens[i], "(") or isSym(tokens[i], "{") or isSym(tokens[i], "[") then
                        depth = depth + 1
                    elseif isSym(tokens[i], ")") or isSym(tokens[i], "}") or isSym(tokens[i], "]") then
                        depth = depth - 1
                    elseif depth == 0 and isSym(tokens[i], "=") then
                        eqIdx = i
                        break
                    end
                end
                local upto = eqIdx and (eqIdx - 1) or #tokens
                if eqIdx then
                    renameTokenRange(tokens, eqIdx + 1, #tokens, scopeStack)
                end
                for i = 2, upto do
                    if tokens[i].type == "IDENTIFIER" and not isLua54Attrib(tokens, i) then
                        addToScopeForce(scopeStack[#scopeStack], tokens[i].value)
                    end
                end
                renameTokenRange(tokens, 2, upto, scopeStack)
            end
        else
            renameTokens(tokens, scopeStack)
        end

    elseif t == "ReturnStatement" then
        if node.values and node.values.tokens then
            renameTokens(node.values.tokens, scopeStack)
        end

    elseif t == "BreakStatement" then
        -- nothing to rename

    elseif t == "LocalStatement" then
        if node.values and node.values.tokens then
            renameTokens(node.values.tokens, scopeStack)
        end
        local names = collectLocalNames(node)
        for _, name in ipairs(names) do
            addToScopeForce(scopeStack[#scopeStack], name)
        end
        if node.vars and node.vars.tokens then
            renameTokens(node.vars.tokens, scopeStack)
        end

    elseif t == "AssignmentStatement" then
        if node.values and node.values.tokens then
            renameTokens(node.values.tokens, scopeStack)
        end
        if type(node.vars) == "table" then
            if node.vars.type == "Expression" then
                renameTokens(node.vars.tokens, scopeStack)
            elseif type(node.vars) == "table" and node.vars[1] then
                for _, v in ipairs(node.vars) do
                    if v.tokens then renameTokens(v.tokens, scopeStack) end
                end
            end
        end

    elseif t == "FunctionCallStatement" then
        if node.call and node.call.tokens then
            renameTokens(node.call.tokens, scopeStack)
        end

    elseif t == "WhileStatement" then
        renameTokens(node.condition and node.condition.tokens, scopeStack)
        local wScope = newScope()
        table.insert(scopeStack, wScope)
        walkAndRename(node.body, scopeStack)
        table.remove(scopeStack)

    elseif t == "ForStatement" then
        local head = node.head or {}
        local eqIdx = nil
        for i = 1, #head do
            if head[i].type == "SYMBOL" and head[i].value == "=" then eqIdx = i; break end
        end
        if eqIdx then
            renameTokenRange(head, eqIdx + 1, #head, scopeStack)
        end
        local fScope = newScope()
        table.insert(scopeStack, fScope)
        local forVarNames = collectForVarNames(node.head)
        for _, name in ipairs(forVarNames) do
            addToScope(fScope, name)
        end
        local upto = eqIdx and (eqIdx - 1) or #head
        renameTokenRange(head, 1, upto, scopeStack)
        walkAndRename(node.body, scopeStack)
        table.remove(scopeStack)

    elseif t == "ForInStatement" then
        renameTokens(node.exps and node.exps.tokens, scopeStack)
        local fiScope = newScope()
        table.insert(scopeStack, fiScope)
        local forInVarNames = collectForInVarNames(node.vars)
        for _, name in ipairs(forInVarNames) do
            addToScope(fiScope, name)
        end
        renameTokens(node.vars and node.vars.tokens, scopeStack)
        walkAndRename(node.body, scopeStack)
        table.remove(scopeStack)

    elseif t == "RepeatStatement" then
        local rScope = newScope()
        table.insert(scopeStack, rScope)
        walkAndRename(node.body, scopeStack)
        renameTokens(node.condition and node.condition.tokens, scopeStack)
        table.remove(scopeStack)

    elseif t == "IfStatement" then
        for _, clause in ipairs(node.clauses) do
            renameTokens(clause.condition and clause.condition.tokens, scopeStack)
            local cScope = newScope()
            table.insert(scopeStack, cScope)
            walkAndRename(clause.body, scopeStack)
            table.remove(scopeStack)
        end
        if node.elseBody then
            local eScope = newScope()
            table.insert(scopeStack, eScope)
            walkAndRename(node.elseBody, scopeStack)
            table.remove(scopeStack)
        end

    elseif t == "FunctionStatement" then
        local head = node.head or {}
        local parenIdx = nil
        for i, tok in ipairs(head) do
            if isSym(tok, "(") then parenIdx = i; break end
        end

        -- Add local function name to OUTER scope before pushing fnScope
        if node.isLocal then
            for _, tok in ipairs(head) do
                if tok.type == "IDENTIFIER" then
                    addToScope(scopeStack[#scopeStack], tok.value)
                    break
                end
            end
        end

        -- Rename the function name part (before `(`) using the OUTER scope only
        local nameEnd = parenIdx and (parenIdx - 1) or #head
        if nameEnd >= 1 then
            renameTokenRange(head, 1, nameEnd, scopeStack)
        end

        -- Create inner function scope
        local fnScope = newScope()
        table.insert(scopeStack, fnScope)

        -- Colon method (`function obj:method(...)`) has an implicit `self` parameter
        -- whose name must remain literal `self` and shadow any outer `self` binding.
        if isColonMethodHead(head) then
            fnScope.map["self"] = "self"
        end

        -- Add explicit parameters
        local paramNames = collectParamNames(head)
        for _, name in ipairs(paramNames) do
            addToScopeForce(fnScope, name)
        end

        -- Rename parameter list (from `(` onward) using fnScope
        if parenIdx then
            renameTokenRange(head, parenIdx, #head, scopeStack)
        end

        walkAndRename(node.body, scopeStack)
        table.remove(scopeStack)

    elseif t == "DoStatement" then
        local doScope = newScope()
        table.insert(scopeStack, doScope)
        walkAndRename(node.body, scopeStack)
        table.remove(scopeStack)

    elseif t == "LabelStatement" then
        -- nothing to rename

    elseif t == "GotoStatement" then
        -- nothing to rename
    end
end

function RenameVariablesInAST(ast)
    local globalScope = newScope()
    local globals = {"print", "type", "tostring", "tonumber", "ipairs", "pairs",
        "next", "select", "unpack", "pcall", "xpcall", "error", "assert",
        "require", "dofile", "load", "loadfile", "rawget", "rawset",
        "rawequal", "setmetatable", "getmetatable", "math", "string",
        "table", "io", "os", "debug", "_G", "coroutine", "bit32", "utf8",
    }
    for _, name in ipairs(globals) do
        globalScope.map[name] = name
    end

    local scopeStack = { globalScope }
    walkAndRename(ast, scopeStack)
end

function RenameVariables(code, length)
    return code
end
