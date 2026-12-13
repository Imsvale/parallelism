-- Adds the mod's params to the toolbar of every track type, and shows the extra tracks
-- as a preview while dragging. The base game builds the params in a file-local function
-- without an extension point, so the module functions that the construction menu calls
-- are wrapped instead.

local construction_react_util = require "::/gui/construction/construction_react_util.tl"
local builtin = require "::/gui/main/builtin.lua"
local shared = require "parallelism_shared.lua"
local geometry = require "parallelism_geometry.lua"
local planner = require "parallelism_planner.lua"
local overlay = require "parallelism_overlay.lua"

local patch = {}

-- dev aid: tooltip calls about the same drag that count as holding it still (about a
-- second), see where the refused plan is logged
local HOLD_STILL_CALLS = 60

-- how often (ms) a tooltip call checks that the existing edges and nodes the preview
-- names are still there
local REFS_CHECK_MS = 250

-- dev experiment: a Selector in the road builder, to see the build click (it disables
-- the builder, see where it is added)
local SPIKE_SELECTOR = false

--------------------------------------------------------------------------------
-- preview

-- Planned proposals for the extra tracks of the drag in progress. Written when the
-- builder reports a new live proposal, read by the preview components.
local preview = {
	version = 0,
	count = 1,
	side = shared.SIDE_RIGHT,
	spacing = nil,
	gap = 0,
	reverse = false,
	builder = shared.TRACK_BUILDER,
	signature = nil,
	proposals = {},
	-- per track, filled in by the preview components once the game has evaluated them
	costs = {},
	failed = {},
	-- town buildings the game reported in the way during this drag ({ construction,
	-- building }); the plan names those it still passes for removal, as the builder does
	-- for its own track. bulldozeVersion counts additions, to plan again after one.
	bulldoze = {},
	bulldozeKnown = {},
	bulldozeVersion = 0,
	plannedBulldozeVersion = 0,
	bulldozeList = {},
}

local function clearPreview()
	-- the drag is over: buildings it ran into are not in the way of the next one
	if #preview.bulldoze > 0 then
		preview.bulldoze = {}
		preview.bulldozeKnown = {}
		preview.bulldozeVersion = preview.bulldozeVersion + 1
		preview.bulldozeList = {}
	end
	if preview.wireframeEdges then
		preview.wireframeEdges = nil
		preview.version = preview.version + 1
	end
	if preview.refused then
		preview.refused = nil
		preview.version = preview.version + 1
	end
	if #preview.proposals > 0 then
		preview.proposals = {}
		preview.costs = {}
		preview.failed = {}
		preview.warning = nil
		preview.gameMessage = nil
		preview.signature = nil
		preview.version = preview.version + 1
	end
end

-- identifies a drawn proposal, to plan again only when the drag changed
local function signatureOf(drawn)
	return planner.signatureOf(drawn, preview.count, preview.side, preview.spacing, preview.gap, preview.reverse,
		preview.resName)
end

local previewDebounce = planner.newDebounce(planner.PLAN_EVERY, planner.CHEAP_PLAN_MS)

-- A refused plan, to show instead of nothing: its edges, those at a problem the planner
-- located marked red (the nearest ones to each spot, both where it is at a node); all
-- red when it located none.
local function refusedLines(stats)
	local lines = {}
	for __, e in ipairs(stats.plan or {}) do
		lines[#lines + 1] = { edge = e.edge }
	end
	-- a parallel the planner could not place at all: red
	for __, e in ipairs(stats.unplaced or {}) do
		lines[#lines + 1] = { edge = e, red = true }
	end
	local points = stats.problemPoints or {}
	for __, p in ipairs(points) do
		local distances, best = {}, math.huge
		for i, l in ipairs(lines) do
			distances[i] = geometry.distanceToEdge(p, l.edge)
			best = math.min(best, distances[i])
		end
		for i, l in ipairs(lines) do
			if distances[i] <= best + 0.5 then
				l.red = true
			end
		end
	end
	if #points == 0 then
		for __, l in ipairs(lines) do
			l.red = true
		end
	end
	return #lines > 0 and lines or nil
end

-- dev aid: what the preview costs, logged every 100 tooltip calls (countPreviewCall)
-- (idleMs: the calls that changed nothing; draws: the builder's action drawn; lineBuilds,
-- lineMs: the plan's lines built for it, the rest of the draws reused them)
local function newPreviewPerf()
	return { calls = 0, changes = 0, ms = 0, idleMs = 0, judged = 0, judgeMs = 0, paced = 0, rendered = 0, lagMs = 0, maxLagMs = 0,
		draws = 0, lineBuilds = 0, lineMs = 0 }
end
local previewPerf = newPreviewPerf()

local function updatePreview(proposal)
	local drawn = planner.collectDrawnSegments(proposal.proposal, shared.roadTypeOf(preview.builder))
	if #drawn == 0 then
		clearPreview()
		return
	end
	local signature = signatureOf(drawn)
	if signature == preview.signature and preview.bulldozeVersion == preview.plannedBulldozeVersion then
		return
	end
	-- while the drag moves the preview follows every few changes, and settles where it
	-- stops; a building newly found in the way is planned again right away
	local planKey = signature .. "|" .. preview.bulldozeVersion
	if not previewDebounce.shouldPlan(planKey) then
		previewPerf.paced = previewPerf.paced + 1
		return
	end
	previewDebounce.planned(planKey)
	preview.plannedBulldozeVersion = preview.bulldozeVersion
	-- segments of the live proposal can come without a track type, the one selected in
	-- the menu is what is being built
	for __, d in ipairs(drawn) do
		d.template = preview.resName
	end
	-- all extra tracks in one proposal: an action takes only one proposal viewer
	local proposals = {}
	local layout, offsets, reverse = planner.bundleOf(preview.count, preview.side, preview.resName, preview.spacing,
		preview.gap, preview.reverse)
	local started = planner.clockMs()
	-- the node configs the builder made for the drawn nodes, which ours copy (while
	-- dragging the drawn nodes are not in the world yet)
	local nodeConfigs = {}
	-- the comps are references into the proposal: kept alive while planning (planner.pinned)
	local pins = { proposal }
	pcall(function()
		for __, nc in ipairs(planner.pinned(proposal.proposal.nodeConfigsToAdd, pins)) do
			nodeConfigs[nc.entity] = nc.comp
		end
	end)
	local planned, stats = planner.makeProposal(drawn, offsets, nil, false,
		{ reverse = reverse, layout = layout, nodeConfigs = nodeConfigs, wireframe = preview.wireframe, overlay = proposal.proposal })
	pins = nil
	preview.wireframeEdges = preview.wireframe and stats.wireframe or nil
	-- the cost decides whether the next changes are all planned; slow ones are logged
	if started then
		local took = planner.clockMs() - started
		previewDebounce.planned(planKey, took)
		if took > 20 and shared.LOG_PLANS then
			shared.log(string.format("perf [" .. shared.nounOf(preview.builder) .. " " .. preview.count .. (shared.SHOW_PREVIEW and "" or ", preview hidden") .. "]: preview plan took %.0f ms (%d drawn, %d edges, %d crossings; %s)", took, #drawn, stats.edges, stats.crossings,
				tostring(stats.timing)))
		end
	end
	-- a plan with problems is not shown: the game can crash drawing it
	if stats.edges > 0 and #stats.problems == 0 then
		preview.bulldozeList = planner.buildingsInTheWay(planned, preview.bulldoze)
		if #preview.bulldozeList > 0 then
			planned.constructionsToRemove = preview.bulldozeList
		end
		-- planned against the world after the drawn road: shown and judged together with it
		-- (the builder's part is then drawn twice, the same geometry)
		local ok, joined, refs = pcall(planner.joinWithBuilder, proposal.proposal, planned, preview.resName)
		preview.refs = ok and refs or nil
		if ok then
			-- shown only if the game can judge it: the drag check's judgement of a proposal
			-- threw, then showing the same one crashed the game (StreetShapeFactory, 2026-10-03)
			local judgeStarted = planner.clockMs()
			local judged, err = pcall(function()
				local context = api.type.Context.new()
				context.player = api.engine.util.getPlayer()
				api.engine.util.proposal.makeProposalData(joined, context)
			end)
			if judgeStarted then
				previewPerf.judged = previewPerf.judged + 1
				previewPerf.judgeMs = previewPerf.judgeMs + planner.clockMs() - judgeStarted
			end
			if not judged then
				ok = false
				joined = "the game could not judge it: " .. tostring(err)
			end
		end
		if ok then
			proposals[1] = joined
		else
			shared.log("preview: joining with the builder's proposal failed: " .. tostring(joined))
		end
	else
		preview.bulldozeList = {}
	end
	preview.problems = #stats.problems
	-- (also a plan of no problems of ours the game could not judge: shown all red)
	preview.refused = ((stats.edges > 0 or #(stats.unplaced or {}) > 0) and (#stats.problems > 0 or proposals[1] == nil))
		and refusedLines(stats) or nil
	preview.tooTight = stats.tooTight and stats.minAllowedRadius or nil
	-- dev aid: what the preview planned, next to what the game says about it
	local planned = shared.LOG_PLANS and string.format("%d drawn, %d edges, %d anchored, %d crossings, %d too shallow, %d moved, %d dropped, %d problems%s",
		#drawn, stats.edges, stats.anchored, stats.crossings, stats.shallow, stats.moved, stats.dropped, #stats.problems,
		#stats.problems > 0 and (" (" .. stats.problems[1] .. ")") or "")
	if planned and planned ~= preview.loggedPlan then
		preview.loggedPlan = planned
		shared.log("preview planned: " .. planned)
		-- dev aid: a plan with crossings in full, the game's crashes so far came with those
		if (stats.crossings > 0 or stats.anchored > 0 or stats.moved > 0 or stats.reused > 0) and #stats.problems == 0 then
			shared.log("  preview plan: " .. planner.planToString(stats.plan))
			for __, e in ipairs(stats.removedEdges or {}) do
				shared.log("  preview removes edge " .. planner.describeEntity(e))
			end
			for __, n in ipairs(stats.removedNodes or {}) do
				shared.log("  preview removes node " .. planner.describeEntity(n))
			end
		end
	end
	preview.selfCrossing = stats.selfCrossing
	-- the plan the viewer shows, logged when the game objects to it
	preview.plan = stats.plan
	preview.firstProblem = stats.problems[1]
	preview.notes = stats.notes
	preview.problemAt = stats.problemPoints and stats.problemPoints[1] or nil
	preview.stillCalls = 0
	preview.stillLogged = false
	preview.shortPiece = stats.shortPiece ~= nil
	preview.existingBend = stats.existingBend ~= nil
	preview.junctions = stats.junctions > 0
	preview.roadJunctions = preview.builder == shared.STREET_BUILDER and (stats.crossings + stats.anchored) > 0
	-- the crossing angle, for the refusal's text (Better Construction Tooltip's option)
	preview.spacingAngle = stats.spacingAngle
	-- the drag check waits for the game's verdict on plans like this (game script)
	preview.needsVerdict = (stats.crossings + stats.anchored) > 0
	preview.shallow = stats.shallow
	preview.tooClose = stats.junctionsTooClose
	preview.nearBend = stats.nearBend
	preview.signature = signature
	preview.proposals = proposals
	preview.costs = {}
	preview.failed = {}
	preview.warning = nil
	preview.gameMessage = nil
	preview.version = preview.version + 1
	-- dev aid: when this plan was made, to measure how long it takes to be drawn
	preview.plannedAt = planner.clockMs()
	preview.plannedVersion = preview.version
end

-- Tooltip line with the tightest curve of the drawn track: by its ends (as an arc) and
-- at its tightest point (what the game checks against the type's minimum radius; the
-- builder's cubic edges bend about 0.8 % tighter mid-edge). nil for a straight drag.
local function radiusLine(proposal, builder)
	if not shared.SHOW_RADIUS then
		return nil
	end
	local drawn = planner.collectDrawnSegments(proposal.proposal, shared.roadTypeOf(builder))
	local byEnds, along = math.huge, math.huge
	for __, d in ipairs(drawn) do
		local e = d.edge
		byEnds = math.min(byEnds, geometry.radius(e.p0, e.p1, e.t0, e.t1))
		along = math.min(along, geometry.minRadiusAlong(e))
	end
	if #drawn == 0 then
		return nil
	end
	if byEnds == math.huge then
		return "Radius: straight"
	end
	return string.format("Radius: %.1f m (tightest %.1f m)", byEnds, along)
end

-- tooltip line for the extra tracks, with their costs once known
local function previewSummary()
	local total, known, failed = 0, 0, 0
	for i = 1, #preview.proposals do
		if preview.costs[i] then
			total = total + preview.costs[i]
			known = known + 1
		end
		if preview.failed[i] then
			failed = failed + 1
		end
	end
	local text = "Parallel " .. shared.nounOf(preview.builder) .. ": " .. (preview.count - 1) .. " more"
	if known == #preview.proposals and known > 0 then
		text = text .. ", " .. api.util.formatMoney(total)
	end
	if preview.junctions then
		text = text .. " (would make a junction, not supported yet)"
	elseif preview.selfCrossing then
		text = text .. " (would cross each other)"
	elseif preview.existingBend then
		text = text .. " (would cross a track where it bends too tightly)"
	elseif preview.shortPiece then
		text = text .. " (would leave a piece too short to build)"
	elseif (preview.shallow or 0) > 0 then
		-- the game script refuses the drag for this, see checkPlayerProposal
		text = text .. " (angle is too shallow)"
	elseif preview.nearBend then
		text = text .. " (too close to a bend)"
	elseif preview.tooClose then
		text = text .. " (too close to another junction)"
	elseif preview.tooTight then
		text = text .. " (too much curvature on inner parallel " .. (preview.builder == shared.STREET_BUILDER and "road" or "track") .. ")"
	elseif (preview.problems or 0) > 0 then
		text = text .. " (cannot be laid out here)"
	elseif failed > 0 then
		text = text .. " (cannot be built" .. (preview.gameMessage and (": " .. preview.gameMessage) or "") .. ")"
		-- roads crossing or joining roads need room between their junctions, depending on
		-- the angle (seen 2026-10-02: near 90 degrees the road builder's own spacing is
		-- too little); no single number decides it, the player adjusts
		if preview.roadJunctions then
			text = text .. "\n" .. _("Junctions too close together? Try more spacing.")
		end
	elseif preview.warning then
		text = text .. " (game notes: " .. preview.warning .. ")"
	end
	return text
end

-- dev aid (shared.DEBUG_WIREFRAME): the whole plan as lines, drawn by the game without
-- judging it, so also for plans that are refused. Colors by kind of edge.
local WIREFRAME_COLORS = {
	drawn = { 1, 1, 1, 0.9 },        -- the drawn track, as the planner collected it
	ours = { 0, 0.9, 1, 0.9 },       -- new track of the mod
	existing = { 1, 0.85, 0, 0.9 },  -- existing track cut or reshaped, added again
	removed = { 1, 0.1, 0.1, 0.6 },  -- existing track the plan removes
}
-- node markers and lines: the network overlay's (parallelism_overlay.lua)
local NODE_MARKER = overlay.NODE_MARKER
local JUNCTION_MARKER = overlay.JUNCTION_MARKER
local MAX_NODE_MARKERS = overlay.MAX_NODE_MARKERS
-- Line objects by geometry (to the millimeter) and look, kept from one plan's lines to
-- the next: dragging changes a few pieces of the plan, the rest come back the same.
-- (cur: those of the lines being built, prev: of the lines before; the others go.)
local lineObjects = { cur = {}, prev = {} }

local function reuseOrMake(key, make)
	local line = lineObjects.cur[key] or lineObjects.prev[key]
	if line == nil then
		line = make()
	end
	lineObjects.cur[key] = line
	return line
end

local function makeWireframeEdge(e, color, width)
	local key = string.format("e%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f|%g,%g,%g,%g|%g", e.p0.x, e.p0.y, e.p0.z,
		e.p1.x, e.p1.y, e.p1.z, e.t0.x, e.t0.y, e.t1.x, e.t1.y, color[1], color[2], color[3], color[4], width)
	return reuseOrMake(key, function()
		return overlay.makeEdge(e, color, width)
	end)
end

local function addNodeMarker(edges, p, h, color)
	local key = string.format("%s%.3f,%.3f,%.3f|%g|%g,%g,%g,%g", overlay.markerShape, p.x, p.y, p.z, h, color[1], color[2], color[3], color[4])
	local lines = reuseOrMake(key, function()
		local list = {}
		overlay.addNodeMarker(list, p, h, color)
		return list
	end)
	for __, l in ipairs(lines) do
		edges[#edges + 1] = l
	end
end

local wireframeFailed = false

-- The wireframe of a native build (count 1): the builder's live proposal (drawn edges,
-- the pieces of edges it cuts, the edges it removes). For studying what the builder does.
-- The existing network around it is the builder's network view, which comes on with the
-- same Wireframe setting (parallelism_overlay.lua). Returns the list only when the
-- proposal differs from the one with signature `last` (the builder asks many times a
-- second, also while the drag holds still), and the proposal's signature.
local function nativeWireframe(proposal, builder, last)
	local sp = proposal.proposal
	local drawn = planner.collectDrawnSegments(sp, shared.roadTypeOf(builder))
	local signature = #drawn > 0 and string.format("%d|%.2f,%.2f|%.2f,%.2f|%d|%d", #drawn, drawn[1].edge.p0.x, drawn[1].edge.p0.y,
		drawn[#drawn].edge.p1.x, drawn[#drawn].edge.p1.y, #sp.addedSegments, #sp.removedSegments) or nil
	if signature == last then
		return nil, signature
	end
	local list = {}
	local drawnEdge = {}
	for __, d in ipairs(drawn) do
		list[#list + 1] = { edge = d.edge, kind = "drawn" }
		drawnEdge[d.entity] = true
	end
	for __, s in ipairs(sp.addedSegments) do
		if not drawnEdge[s.entity] then
			list[#list + 1] = { edge = planner.toEdge(s.comp), kind = "existing" }
		end
	end
	for __, s in ipairs(sp.removedSegments) do
		list[#list + 1] = { edge = planner.toEdge(s.comp), kind = "removed" }
	end
	return list, signature
end

-- A refused plan drawn as lines (preview.refused): white, the problem in red.
local REFUSED_COLOR = { 1, 1, 1, 0.6 }
local PROBLEM_COLOR = { 1, 0.15, 0.15, 1 }
local refusedFailed = false

local function makeRefused()
	if refusedFailed or not preview.refused then
		return nil
	end
	local ok, result = pcall(function()
		local plain, red = {}, {}
		for __, l in ipairs(preview.refused) do
			local e = l.edge
			-- (a zero-length edge crashed the game drawing it, see makeWireframe)
			local t0 = math.sqrt(e.t0.x * e.t0.x + e.t0.y * e.t0.y)
			local t1 = math.sqrt(e.t1.x * e.t1.x + e.t1.y * e.t1.y)
			if geometry.arcLength(e) >= 0.1 and t0 > 1e-3 and t1 > 1e-3 then
				if l.red then
					red[#red + 1] = makeWireframeEdge(e, PROBLEM_COLOR, 0.8)
				else
					plain[#plain + 1] = makeWireframeEdge(e, REFUSED_COLOR, 0.4)
				end
			end
		end
		-- the red ones on top
		for __, e in ipairs(red) do
			plain[#plain + 1] = e
		end
		if #plain == 0 then
			return nil
		end
		return plain
	end)
	if not ok then
		refusedFailed = true
		shared.log("drawing a refused plan failed, off until the game restarts: " .. tostring(result))
		return nil
	end
	return result
end

local function makeWireframe()
	if wireframeFailed or not preview.wireframeEdges then
		return nil
	end
	local ok, result = pcall(function()
		local edges = {}
		-- the spot a refused plan names: a small white dot, 3 m across
		if preview.problemAt then
			addNodeMarker(edges, preview.problemAt, 1.5, { 1, 1, 1, 1 })
		end
		-- node markers at the ends of the edges: by position, with the edges meeting there
		-- (removed ones not counted, they are gone after the build)
		local nodes, order = {}, {}
		for __, w in ipairs(preview.wireframeEdges) do
			-- a refused plan can hold degenerate edges (a drag just started, a track turned
			-- inside out); drawing one of zero length crashed the game
			-- (edge_geometry_util.h: transport::VisitEdge: len > 0)
			local e = w.edge
			local t0 = math.sqrt(e.t0.x * e.t0.x + e.t0.y * e.t0.y)
			local t1 = math.sqrt(e.t1.x * e.t1.x + e.t1.y * e.t1.y)
			if geometry.arcLength(e) >= 0.1 and t0 > 1e-3 and t1 > 1e-3 then
				-- removed edges a little wider, so the pieces drawn on top of them stay visible
				edges[#edges + 1] = makeWireframeEdge(e, WIREFRAME_COLORS[w.kind] or WIREFRAME_COLORS.ours, w.kind == "removed" and 0.8 or 0.4)
				for __, p in ipairs({ e.p0, e.p1 }) do
					local key = string.format("%.1f,%.1f", p.x, p.y)
					local n = nodes[key]
					if n == nil then
						n = { position = p, count = 0, kind = w.kind }
						nodes[key] = n
						order[#order + 1] = n
					end
					if w.kind ~= "removed" then
						n.count = n.count + 1
						if n.kind == "removed" then
							n.kind = w.kind
						end
					end
				end
			end
		end
		for i, n in ipairs(order) do
			if i > MAX_NODE_MARKERS then
				break
			end
			addNodeMarker(edges, n.position, n.count >= 3 and JUNCTION_MARKER or NODE_MARKER, overlay.MARKER_COLOR)
		end
		return edges
	end)
	if not ok then
		-- once: a wrong guess at the API should not cost every frame
		wireframeFailed = true
		shared.log("wireframe failed, off until the game restarts: " .. tostring(result))
		return nil
	end
	return result
end

-- The plan's lines, built once per plan (preview version) and reused for every draw of
-- it: the builder's action is drawn far more often than the plan changes (the camera, the
-- builder's own state, the network view).
local planLinesCache = { kind = nil, version = nil, lines = nil, markers = nil }

local function planLines(kind, make)
	local c = planLinesCache
	if c.kind ~= kind or c.version ~= preview.version or c.markers ~= overlay.markerGeneration then
		local started = shared.LOG_PLANS and planner.clockMs()
		lineObjects.prev, lineObjects.cur = lineObjects.cur, {}
		c.kind, c.version, c.markers, c.lines = kind, preview.version, overlay.markerGeneration, make()
		if started then
			previewPerf.lineBuilds = previewPerf.lineBuilds + 1
			previewPerf.lineMs = previewPerf.lineMs + ((planner.clockMs() or started) - started)
		end
	end
	return c.lines
end

-- The preview of one extra track: the game's own proposal viewer, which draws the
-- proposal and evaluates its costs and errors. It must go into the action descriptor
-- as a builtin, a recipe of the mod's own there crashes the game.
local function makeViewer(index)
	local version = preview.version
	-- what this viewer shows, for its verdict even if the preview has moved on by the
	-- time the game has judged it (the builder can alternate between two drags, and a
	-- verdict only for the current one never arrived, 2026-10-03)
	local shown = {
		signature = preview.signature,
		roadJunctions = preview.roadJunctions and true or false,
		spacingAngle = preview.spacingAngle,
		bulldozeConstructions = {},
		bulldozeBuildings = {},
	}
	do
		local inList = {}
		for __, c in ipairs(preview.bulldozeList) do
			inList[c] = true
		end
		for __, c in ipairs(preview.bulldoze) do
			if inList[c.construction] then
				shown.bulldozeConstructions[#shown.bulldozeConstructions + 1] = c.construction
				shown.bulldozeBuildings[#shown.bulldozeBuildings + 1] = c.building
			end
		end
	end
	local function sendVerdict(errorState)
		pcall(function()
			api.gui.fireGuiScriptEvent(shared.EVENT_ID, shared.EVENT_PREVIEW_VERDICT, {
				signature = shown.signature,
				critical = errorState.critical and true or false,
				message = #errorState.messages > 0 and tostring(errorState.messages[1]) or nil,
				-- roads making junctions: the refusal suggests more spacing
				roadJunctions = shown.roadJunctions,
				spacingAngle = shown.spacingAngle,
				-- the buildings the preview bulldozes, for the build
				bulldozeConstructions = shown.bulldozeConstructions,
				bulldozeBuildings = shown.bulldozeBuildings,
			})
		end)
	end
	return builtin.ProposalViewer{
		simpleProposal = preview.proposals[index],
		onCreateProposalData = function(proposalData)
			if version ~= preview.version then
				-- the preview has moved on: the verdict still counts for the drag shown
				sendVerdict(proposalData.errorState)
				return
			end
			do
				local errorState = proposalData.errorState
				preview.costs[index] = proposalData.costs
				-- town buildings in the way: plan again with them bulldozed, as the builder
				-- does for its own track (it reports them for removal, ours come back as
				-- collisions); the verdict waits for that plan
				local foundBuildings = false
				pcall(function()
					for __, e in ipairs(proposalData.collisionInfo.collisionEntities) do
						local candidate = planner.townBuildingCandidate(e.entity)
						if candidate and not preview.bulldozeKnown[candidate.construction] then
							preview.bulldozeKnown[candidate.construction] = true
							preview.bulldoze[#preview.bulldoze + 1] = candidate
							foundBuildings = true
						end
					end
				end)
				if foundBuildings then
					preview.bulldozeVersion = preview.bulldozeVersion + 1
					return
				end
				-- Any message stops the build, critical or not (seen in game: a single track
				-- with "Too Much Curvature" did not build). The one exception: Collision for
				-- roads, which the preview reports next to a road end the drawn road is about to
				-- continue (judged before the drawn road exists) and which builds. Same rule as
				-- the drag check in the game script.
				local message = #errorState.messages > 0 and tostring(errorState.messages[1]) or nil
				-- (not with junctions in the plan: there the collision was real, and the build
				-- failed after the drawn road was built, 2026-10-02)
				local roadEndArtifact = message == "Collision" and preview.builder == shared.STREET_BUILDER
					and not preview.roadJunctions
				preview.failed[index] = errorState.critical or (message ~= nil and not roadEndArtifact)
				-- the drag check (game script) refuses a drag the game would not build; the
				-- build bulldozes what the preview does
				sendVerdict(errorState)
				preview.warning = (not preview.failed[index] and message) or nil
				preview.gameMessage = message
				-- dev aid: what the game says about the preview, when that changes
				if not shared.LOG_PLANS then
					return
				end
				local messages = {}
				for __, m in ipairs(errorState.messages) do
					messages[#messages + 1] = tostring(m)
				end
				for __, w in ipairs(errorState.warnings) do
					messages[#messages + 1] = "warning: " .. tostring(w)
				end
				local verdict = "critical " .. tostring(errorState.critical) .. (#messages > 0 and (", " .. table.concat(messages, "; ")) or "")
				if verdict ~= preview.loggedVerdict then
					preview.loggedVerdict = verdict
					shared.log("preview verdict: " .. verdict)
					-- dev aid: the plan the game objects to, for tests/analyze_plan.lua
					if #messages > 0 and preview.plan then
						shared.log("  judged plan: " .. planner.planToString(preview.plan))
					end
					-- dev aid: what the preview collides with
					pcall(function()
						local collision = proposalData.collisionInfo
						for __, e in ipairs(collision.collisionEntities) do
							shared.log("  preview collides with " .. planner.describeEntity(e.entity))
						end
						for entity in pairs(collision.autoRemovalEntity2models) do
							shared.log("  preview would auto-remove " .. planner.describeEntity(entity))
						end
						for __, entity in ipairs(collision.buildingEntities) do
							shared.log("  preview building entity " .. planner.describeEntity(entity))
						end
					end)
				end
			end
		end,
		entityForRefundableContext = api.engine.util.getPlayer(),
		-- the version must be in the id: with one id for the whole drag the viewer does
		-- not pick up a changed proposal (tried in game)
		proposalId = "imsvale_parallelism_preview," .. index .. "," .. version,
	}
end

-- The toolbar params of the builder being rendered. Changing a param redraws the
-- construction menu's action, which is how a new preview gets into it.
-- getActionParams gets two of them (main and sub list), the base game finds the
-- toolbar params in the second, so both are tried
local paramRefs = {}

local function paramsApi(ref)
	if ref == nil or ref:hasExpired() then
		return nil
	end
	local wrap = ref:get()
	if wrap == nil or wrap:getIdentity() == nil then
		return nil
	end
	return wrap:getApi()
end

-- An open builder is redrawn when the network overlay changes: the hidden redraw param
-- is bumped (negative values: not the preview's versions). With no builder open any more,
-- the builder's view of the network ends.
overlay.onChange = function(version)
	for __, ref in ipairs(paramRefs) do
		local api_ = paramsApi(ref)
		local info = api_ and api_.getParamByKey(shared.KEY_REDRAW)
		if info then
			api_.changeParam(info.index, -version)
			return
		end
	end
	overlay.setBuilderView(false)
end

local lastLoggedRedraw = nil

-- dev aid: how often the builder asks for its tooltip lines, how often that changes the
-- preview (each change redraws the menu and has the game evaluate the preview), and the
-- lua time spent, logged every 100 calls

local function countPreviewCall(changed, started)
	if not shared.LOG_PLANS then
		return
	end
	previewPerf.calls = previewPerf.calls + 1
	if changed then
		previewPerf.changes = previewPerf.changes + 1
	end
	local now = planner.clockMs()
	if started and now then
		previewPerf.ms = previewPerf.ms + (now - started)
		if not changed then
			previewPerf.idleMs = previewPerf.idleMs + (now - started)
		end
	end
	if previewPerf.calls >= 100 then
		shared.log(string.format("perf [" .. shared.nounOf(preview.builder) .. " " .. preview.count .. (shared.SHOW_PREVIEW and "" or ", preview hidden") .. "]: %d tooltip calls, %d preview changes (each a menu redraw), %.0f ms preview lua (%.0f ms in calls that changed nothing; %d judged by the game in %.0f ms); %d changes held back by pacing, %d plans drawn, %.0f ms on average from plan to drawn (most %.0f ms); %d draws of the builder, %d line builds in %.0f ms",
			previewPerf.calls, previewPerf.changes, previewPerf.ms, previewPerf.idleMs, previewPerf.judged, previewPerf.judgeMs,
			previewPerf.paced, previewPerf.rendered, previewPerf.rendered > 0 and previewPerf.lagMs / previewPerf.rendered or 0, previewPerf.maxLagMs,
			previewPerf.draws, previewPerf.lineBuilds, previewPerf.lineMs))
		previewPerf = newPreviewPerf()
	end
end

-- bumps the hidden redraw param to the preview version
local function requestRedraw()
	local ok, err = pcall(function()
		for __, ref in ipairs(paramRefs) do
			local api_ = paramsApi(ref)
			local info = api_ and api_.getParamByKey(shared.KEY_REDRAW)
			if info then
				if info.value ~= preview.version then
					api_.changeParam(info.index, preview.version)
				end
				return
			end
		end
		shared.log("preview redraw: redraw param not found")
	end)
	if not ok then
		shared.log("preview redraw failed: " .. tostring(err))
	end
end

-- set while the track builder with extra tracks is being rendered, so the action
-- descriptor rendered right after it gets the preview components
local injectPreview = false

-- Spacing, in meters: the gap between the edges of neighboring roads or tracks (0 =
-- touching), default the gap the game leaves (the road builder's snap, a track type's
-- trackDistance less its width). Returns the slider's smallest, largest and default value.
local function spacingRange(_builder, resName)
	return 0, shared.MAX_SPACING, planner.defaultGap(resName)
end

-- The count of roads or tracks (the drawn one included) as the toolbar holds it: a
-- slider's number, read as a whole one.
local function readCount(params)
	local value = tonumber(params and params[shared.KEY_COUNT]) or 1
	return math.max(1, math.floor(value + 0.5))
end

-- the Spacing from setting as last seen: the slider shows the gap, or the distance
-- between centers (the gap plus the width)
local spacingFromCenter = false

local function readSpacingFrom(params)
	spacingFromCenter = params ~= nil and params[shared.KEY_SPACING_FROM] == shared.SPACING_FROM_CENTER
end

-- The Spacing slider only redraws its text when its value (or its definition) changes,
-- so a change of Spacing from alone left it showing the other measure. The value is
-- moved by a millionth of a meter (onto its step if off it, else just above it), which
-- redraws it; the plan cannot tell the difference. Always a change: tied to the setting,
-- a value the player had moved onto a step meanwhile was not (2026-10-06).
local lastSpacingFrom = nil

local function showSpacingFrom()
	if lastSpacingFrom == spacingFromCenter then
		return
	end
	lastSpacingFrom = spacingFromCenter
	local ok, err = pcall(function()
		for __, ref in ipairs(paramRefs) do
			local api_ = paramsApi(ref)
			local info = api_ and api_.getParamByKey(shared.KEY_SPACING)
			local value = info and tonumber(info.value)
			if value then
				local step = shared.SPACING_STEP
				local onStep = math.floor(value / step + 0.5) * step
				api_.changeParam(info.index, math.abs(value - onStep) < 5e-7 and onStep + 1e-6 or onStep)
				return
			end
		end
	end)
	if not ok then
		shared.log("spacing redraw failed: " .. tostring(err))
	end
end

local function spacingNumbers(builder, resName)
	local low, high = spacingRange(builder, resName)
	local numbers = {}
	for i = 0, (high - low) / shared.SPACING_STEP do
		numbers[#numbers + 1] = low + i * shared.SPACING_STEP
	end
	return numbers
end

-- the slider's value is the number itself, as with the base game's height slider
local function spacingOf(params, builder, resName)
	local low, high, default = spacingRange(builder, resName)
	local value = tonumber(params[shared.KEY_SPACING]) or default
	return math.max(low, math.min(high, value))
end

-- the Central gap slider: its numbers, and its value (meters, 0 by default)
local function gapNumbers()
	local numbers = {}
	for i = 0, shared.MAX_GAP / shared.SPACING_STEP do
		numbers[#numbers + 1] = i * shared.SPACING_STEP
	end
	return numbers
end

local function gapOf(params)
	local value = tonumber(params[shared.KEY_GAP]) or 0
	return math.max(0, math.min(shared.MAX_GAP, value))
end

local function hasParam(params, key)
	for __, p in ipairs(params) do
		if p.key == key then
			return true
		end
	end
	return false
end

-- The sides the Side buttons offer, in button order. With at most 2 in all there is no
-- middle, so only left and right.
local function sideChoices(builder)
	if shared.maxCount(builder) <= 2 then
		return { shared.SIDE_LEFT, shared.SIDE_RIGHT }
	end
	return { shared.SIDE_LEFT, shared.SIDE_CENTER_LEFT, shared.SIDE_CENTER_RIGHT, shared.SIDE_RIGHT }
end

local function sideIndex(builder, side)
	for i, s in ipairs(sideChoices(builder)) do
		if s == side then
			return i
		end
	end
	return 1
end

-- true if the builder's toolbar is set to drawing (not replacing or upgrading)
local function isDrawing(builder, params)
	if builder == shared.STREET_BUILDER then
		return params["mode_street"] ~= 3
	end
	return params["mode"] == 1
end

local function makeParams(builder, resName)
	-- the count: a slider from 1 (the drawn one alone) to the mod setting's most
	local maxCount = shared.maxCount(builder)
	local countNumbers = {}
	for i = 1, maxCount do
		countNumbers[i] = i + 0.0
	end
	local streets = builder == shared.STREET_BUILDER
	-- short labels only to fit four buttons
	local choices = sideChoices(builder)
	local sideLabels = #choices > 2 and {
		[shared.SIDE_LEFT] = "L",
		[shared.SIDE_CENTER_LEFT] = "CL",
		[shared.SIDE_CENTER_RIGHT] = "CR",
		[shared.SIDE_RIGHT] = "R",
	} or {
		[shared.SIDE_LEFT] = _("Left"),
		[shared.SIDE_RIGHT] = _("Right"),
	}
	local sideTooltips = {
		[shared.SIDE_LEFT] = streets and _("Parallel roads on the left side") or _("Parallel tracks on the left side"),
		[shared.SIDE_CENTER_LEFT] = streets and _("Uneven split puts the extra road on the left")
			or _("Uneven split puts the extra track on the left"),
		[shared.SIDE_CENTER_RIGHT] = streets and _("Uneven split puts the extra road on the right")
			or _("Uneven split puts the extra track on the right"),
		[shared.SIDE_RIGHT] = streets and _("Parallel roads on the right side") or _("Parallel tracks on the right side"),
	}
	local sideValues, sideValueTooltips = {}, {}
	for i, side in ipairs(choices) do
		sideValues[i] = sideLabels[side]
		sideValueTooltips[i] = sideTooltips[side]
	end
	local spacing = spacingNumbers(builder, resName)
	local spacingLow, spacingHigh, spacingDefault = spacingRange(builder, resName)
	local width = planner.widthOf(resName) or 0

	-- the options for the extra tracks only matter with some
	local function withExtras(params)
		if not isDrawing(builder, params) then
			return "Disabled"
		end
		return readCount(params) > 1 and "Enabled" or "Disabled"
	end

	local result = {
		{
			group = "parallelTracks",
			key = shared.KEY_COUNT,
			name = streets and _("Roads") or _("Tracks"),
			tooltip = streets and _("Number of parallel roads to build.") or _("Number of parallel tracks to build."),
			numbers = countNumbers,
			defaultIndex = 1,
			resetOnCategoryChange = false,
			resetOnMenuClose = false,
			uiType = api.type["enum"].ScriptParamType.Slider,
			stepValueFn = function(value, direction)
				return math.max(1, math.min(maxCount, math.floor(value + 0.5) + direction))
			end,
			formatValueFn = function(value)
				return string.format("%d", math.floor(value + 0.5))
			end,
			yearFrom = 0,
			yearTo = 0,
			location = api.type["enum"].ScriptParamLocation.Toolbar,
			checkEnabledFn = function(params)
				return isDrawing(builder, params) and "Enabled" or "Disabled"
			end,
		},
		{
			group = "parallelTracks",
			key = shared.KEY_SIDE,
			name = _("Side"),
			tooltip = streets and _("Where to put the additional roads, seen in build direction.")
				or _("Where to put the additional tracks, seen in build direction."),
			values = sideValues,
			tooltips = sideValueTooltips,
			-- a split highway's other carriageway goes left where traffic keeps right
			defaultIndex = sideIndex(builder, streets and shared.SIDE_LEFT or shared.SIDE_RIGHT),
			resetOnCategoryChange = false,
			resetOnMenuClose = false,
			uiType = api.type["enum"].ScriptParamType.Button,
			yearFrom = 0,
			yearTo = 0,
			location = api.type["enum"].ScriptParamLocation.Toolbar,
			checkEnabledFn = withExtras,
		},
		{
			group = "parallelTracks",
			key = shared.KEY_SPACING,
			name = _("Spacing"),
			tooltip = streets
				and string.format(_("Standard spacing for selected road: %g m edge to edge, %g m center to center."),
					spacingDefault, spacingDefault + width)
				or string.format(_("Standard spacing for selected track: %g m edge to edge, %g m center to center."),
					spacingDefault, spacingDefault + width),
			numbers = spacing,
			defaultIndex = math.floor((spacingDefault - spacingLow) / shared.SPACING_STEP + 0.5) + 1,
			resetOnCategoryChange = false,
			resetOnMenuClose = false,
			uiType = api.type["enum"].ScriptParamType.Slider,
			yearFrom = 0,
			yearTo = 0,
			location = api.type["enum"].ScriptParamLocation.Toolbar,
			-- in meters, as the base game's height slider steps (precise: half meters)
			stepValueFn = function(value, direction, precise)
				local step = precise and shared.SPACING_STEP or 1
				local newValue = math.floor((value + direction * step) / step + 0.5) * step
				return math.max(spacingLow, math.min(spacingHigh, newValue))
			end,
			formatValueFn = function(value)
				return string.format("%.1f m", spacingFromCenter and value + width or value)
			end,
			checkEnabledFn = function(params)
				readSpacingFrom(params)
				return withExtras(params)
			end,
		},
		{
			group = "parallelTracks",
			key = shared.KEY_SPACING_FROM,
			name = _("Measure from"),
			tooltip = _("Measure spacing edge to edge, or center to center."),
			values = { _("Edge"), _("Center") },
			defaultIndex = shared.SPACING_FROM_EDGE,
			resetOnCategoryChange = false,
			resetOnMenuClose = false,
			uiType = api.type["enum"].ScriptParamType.Button,
			yearFrom = 0,
			yearTo = 0,
			location = api.type["enum"].ScriptParamLocation.Toolbar,
			checkEnabledFn = function(params)
				readSpacingFrom(params)
				return withExtras(params)
			end,
		},
		{
			group = "parallelTracks",
			key = shared.KEY_GAP,
			name = _("Central gap"),
			tooltip = streets and _("Extra space between the two halves of the roads.")
				or _("Extra space between the two halves of the tracks."),
			numbers = gapNumbers(),
			defaultIndex = 1,
			resetOnCategoryChange = false,
			resetOnMenuClose = false,
			uiType = api.type["enum"].ScriptParamType.Slider,
			yearFrom = 0,
			yearTo = 0,
			location = api.type["enum"].ScriptParamLocation.Toolbar,
			stepValueFn = function(value, direction, precise)
				local step = precise and shared.SPACING_STEP or 1
				local newValue = math.floor((value + direction * step) / step + 0.5) * step
				return math.max(0, math.min(shared.MAX_GAP, newValue))
			end,
			formatValueFn = function(value)
				return string.format("%.1f m", value)
			end,
			checkEnabledFn = withExtras,
		},
	}
	if streets then
		result[#result + 1] = {
			group = "parallelTracks",
			key = shared.KEY_DIRECTION,
			name = _("Direction"),
			tooltip = _("Whether the other half of the roads runs the same way as the drawn one, or against it (the other carriageway of a split highway)."),
			values = { _("Same"), _("Opposite") },
			defaultIndex = shared.DIRECTION_OPPOSITE,
			resetOnCategoryChange = false,
			resetOnMenuClose = false,
			uiType = api.type["enum"].ScriptParamType.Button,
			yearFrom = 0,
			yearTo = 0,
			location = api.type["enum"].ScriptParamLocation.Toolbar,
			checkEnabledFn = withExtras,
		}
	end
	if shared.DEBUG_WIREFRAME then
		result[#result + 1] = {
			group = "parallelTracks",
			key = shared.KEY_WIREFRAME,
			name = "Wireframe",
			tooltip = "White: drawn. Cyan: new. Yellow: re-laid. Red: removed. Gray: existing.",
			values = { "Off", "On" },
			defaultIndex = 1,
			resetOnCategoryChange = false,
			resetOnMenuClose = false,
			uiType = api.type["enum"].ScriptParamType.Button,
			yearFrom = 0,
			yearTo = 0,
			location = api.type["enum"].ScriptParamLocation.Toolbar,
			-- also with one track or road: then it shows the builder's own plan
			checkEnabledFn = function(params)
				return isDrawing(builder, params) and "Enabled" or "Disabled"
			end,
		}
	end
	result[#result + 1] = {
		-- never shown: the preview changes its value to have the menu redraw the builder
		group = "parallelTracks",
		key = shared.KEY_REDRAW,
		name = "",
		values = { "" },
		numbers = { 0 },
		defaultIndex = 1,
		resetOnCategoryChange = true,
		resetOnMenuClose = true,
		uiType = api.type["enum"].ScriptParamType.Button,
		yearFrom = 0,
		yearTo = 0,
		location = api.type["enum"].ScriptParamLocation.Toolbar,
		checkEnabledFn = function(_params)
			return "Hidden"
		end,
	}
	return result
end

-- appends the mod's params to each definition of a builder's menu
local function addParams(definitions, builder)
	for __, definition in ipairs(definitions) do
		definition.params = definition.params or {}
		if not hasParam(definition.params, shared.KEY_COUNT) then
			for __, p in ipairs(makeParams(builder, definition.resName)) do
				definition.params[#definition.params + 1] = p
			end
		end
	end
	return definitions
end

function patch.install()
	if construction_react_util.parallelismPatched then
		shared.log("menu patch already installed")
		return
	end
	construction_react_util.parallelismPatched = true

	local getTrackDefinitions = construction_react_util.getTrackDefinitions
	construction_react_util.getTrackDefinitions = function(...)
		return addParams(getTrackDefinitions(...), shared.TRACK_BUILDER)
	end

	local getStreetDefinitions = construction_react_util.getStreetDefinitions
	construction_react_util.getStreetDefinitions = function(...)
		return addParams(getStreetDefinitions(...), shared.STREET_BUILDER)
	end

	local getActionParams = construction_react_util.getActionParams
	construction_react_util.getActionParams = function(definition, params, ...)
		local builder = nil
		if definition and params then
			if definition.action == "ACTION_TRACK_BUILDER_UPGRADER" then
				builder = shared.TRACK_BUILDER
			elseif definition.action == "ACTION_STREET_BUILDER_UPGRADER" then
				builder = shared.STREET_BUILDER
			end
		end
		local count = 1
		local side, spacing, gap, reverse
		if builder then
			-- the builder's Wireframe on: its view of the network around the camera too, also
			-- while not dragging (parallelism_overlay.lua)
			overlay.setBuilderView(shared.DEBUG_WIREFRAME and params[shared.KEY_WIREFRAME] == 2)
			-- the replace / upgrade mode keeps the count value but must not build anything extra
			count = isDrawing(builder, params) and readCount(params) or 1
			side = sideChoices(builder)[params[shared.KEY_SIDE] or 0] or shared.SIDE_RIGHT
			spacing = spacingOf(params, builder, definition.resName)
			gap = gapOf(params)
			readSpacingFrom(params)
			reverse = builder == shared.STREET_BUILDER and params[shared.KEY_DIRECTION] == shared.DIRECTION_OPPOSITE
			-- the game script runs on another lua state, this event is the way across
			api.gui.fireGuiScriptEvent(shared.EVENT_ID, shared.EVENT_SET_PARAMS, {
				builder = builder, count = count, side = side, spacing = spacing, gap = gap, reverse = reverse,
				resName = definition.resName,
			})
		end

		local result = getActionParams(definition, params, ...)

		-- the builder calls this with its live proposal on every change of the drag, the
		-- returned strings go into its tooltip
		local actionParams = result and result.constructionActionParams
		if builder and count > 1 and actionParams and actionParams.getProposalStringsFn then
			-- (repository, isGamepadMode, refParams, entity, notifications, refSublistParams)
			paramRefs = { select(6, ...), select(3, ...) }
			showSpacingFrom()
			if preview.builder ~= builder or preview.count ~= count or preview.side ~= side or preview.spacing ~= spacing
				or preview.gap ~= gap or preview.reverse ~= reverse or preview.resName ~= definition.resName then
				if shared.LOG_PLANS then
					shared.log("menu spacing param = " .. tostring(params[shared.KEY_SPACING]))
				end
				preview.builder = builder
				preview.count = count
				preview.side = side
				preview.spacing = spacing
				preview.gap = gap
				preview.reverse = reverse
				preview.resName = definition.resName
				clearPreview()
			end
			local wireframe = shared.DEBUG_WIREFRAME and params[shared.KEY_WIREFRAME] == 2 or false
			if wireframe ~= preview.wireframe then
				preview.wireframe = wireframe
				-- plan again, with or without the wireframe edges
				clearPreview()
				preview.signature = nil
			end
			-- dev aid: what the hidden redraw param holds, against the preview version
			local redrawValue = tostring(params[shared.KEY_REDRAW])
			if shared.LOG_PLANS and redrawValue ~= lastLoggedRedraw then
				lastLoggedRedraw = redrawValue
				shared.log("redraw param = " .. redrawValue .. ", preview version = " .. preview.version)
			end
			-- the builder clears when the drag is canceled (and after building)
			local edgeBuilder = actionParams.trackEdgeBuilder or actionParams.streetEdgeBuilder
			if edgeBuilder and edgeBuilder.onClearFn then
				local onClear = edgeBuilder.onClearFn
				edgeBuilder.onClearFn = function(...)
					onClear(...)
					overlay.networkChanged()
					local ok, err = pcall(function()
						clearPreview()
						requestRedraw()
					end)
					if not ok then
						shared.log("clearing the preview failed: " .. tostring(err))
					end
				end
			end
			injectPreview = true
			local getProposalStrings = actionParams.getProposalStringsFn
			actionParams.getProposalStringsFn = function(proposal, proposalData)
				local strings = getProposalStrings(proposal, proposalData) or {}
				local ok, err = pcall(function()
					local version = preview.version
					local started = planner.clockMs()
					-- the world changed under the preview (a build): it is planned again. Checked a
					-- few times a second, not on every call: it reads every existing edge and node
					-- the preview names, and each draw checks it anyway before showing it.
					if #preview.proposals > 0 and (started == nil or not preview.refsCheckedAt
						or started - preview.refsCheckedAt >= REFS_CHECK_MS or started < preview.refsCheckedAt) then
						preview.refsCheckedAt = started
						if not planner.refsStillThere(preview.refs) then
							clearPreview()
						end
					end
					if shared.builderRefuses(proposalData) then
						-- the drawn road itself is refused: nothing of ours to show or judge
						if #preview.proposals > 0 then
							clearPreview()
							requestRedraw()
						end
						return
					end
					updatePreview(proposal)
					countPreviewCall(preview.version ~= version, started)
					-- dev aid: a refused drag held still is one the player means, log its plan
					-- once (a moving cursor passes many refused positions nobody wants built);
					-- the tooltip is asked many times a second, also while the drag holds still
					if preview.version == version then
						preview.stillCalls = (preview.stillCalls or 0) + 1
						-- our own refusal, or the game's verdict on the preview
						local gameRefused = false
						for __, f in pairs(preview.failed or {}) do
							gameRefused = gameRefused or f
						end
						local reason = preview.firstProblem or (gameRefused and ("the game: " .. tostring(preview.gameMessage)))
						if shared.LOG_PLANS and reason and not preview.stillLogged and preview.stillCalls >= HOLD_STILL_CALLS and preview.plan then
							preview.stillLogged = true
							shared.log("refused and held still: " .. tostring(reason))
							for __, note in ipairs(preview.notes or {}) do
								shared.log("  note:" .. note)
							end
							shared.log("  refused plan: " .. planner.planToString(preview.plan))
						end
					end
					if preview.version ~= version and (shared.showPreview() or preview.wireframe) then
						requestRedraw()
					end
					local radius = radiusLine(proposal, builder)
					if radius then
						strings[#strings + 1] = radius
					end
					if #preview.proposals > 0 or (preview.problems or 0) > 0 or (preview.shallow or 0) > 0 then
						strings[#strings + 1] = previewSummary()
					end
				end)
				if not ok then
					shared.log("preview failed: " .. tostring(err))
					-- an earlier preview joined with an earlier builder proposal must not stay
					pcall(function()
						clearPreview()
						requestRedraw()
					end)
				end
				return strings
			end
		elseif builder and shared.DEBUG_WIREFRAME and params[shared.KEY_WIREFRAME] == 2 and actionParams
			and actionParams.getProposalStringsFn then
			-- a native build (count 1) with the wireframe on: the builder's own proposal
			paramRefs = { select(6, ...), select(3, ...) }
			if #preview.proposals > 0 then
				preview.proposals = {}
				preview.version = preview.version + 1
			end
			preview.count = count
			preview.builder = builder
			preview.wireframe = true
			preview.problemAt = nil
			local edgeBuilder = actionParams.trackEdgeBuilder or actionParams.streetEdgeBuilder
			if edgeBuilder and edgeBuilder.onClearFn then
				local onClear = edgeBuilder.onClearFn
				edgeBuilder.onClearFn = function(...)
					onClear(...)
					overlay.networkChanged()
					pcall(function()
						preview.wireframeEdges = nil
						preview.nativeSignature = nil
						preview.version = preview.version + 1
						requestRedraw()
					end)
				end
			end
			injectPreview = true
			local getProposalStrings = actionParams.getProposalStringsFn
			actionParams.getProposalStringsFn = function(proposal, proposalData)
				local strings = getProposalStrings(proposal, proposalData) or {}
				local ok, err = pcall(function()
					local list, signature = nativeWireframe(proposal, builder, preview.nativeSignature)
					if signature ~= preview.nativeSignature then
						preview.nativeSignature = signature
						preview.wireframeEdges = list
						preview.version = preview.version + 1
						requestRedraw()
					end
				end)
				if not ok then
					shared.log("native wireframe failed: " .. tostring(err))
				end
				return strings
			end
		else
			clearPreview()
			if builder and (overlay.isOn() or overlay.builderView()) then
				-- a single road or track with the network overlay or the builder's view on: its
				-- refs too, to redraw the menu when the view changes (overlay.onChange below)
				paramRefs = { select(6, ...), select(3, ...) }
			end
			if builder and actionParams and actionParams.getProposalStringsFn and shared.SHOW_RADIUS then
				local getProposalStrings = actionParams.getProposalStringsFn
				actionParams.getProposalStringsFn = function(proposal, proposalData)
					local strings = getProposalStrings(proposal, proposalData) or {}
					local ok, line = pcall(radiusLine, proposal, builder)
					if ok and line then
						strings[#strings + 1] = line
					end
					return strings
				end
			end
		end
		return result
	end

	-- The construction menu renders the builder as an action descriptor whose children
	-- are the builder action and its helpers. The preview components go in there too,
	-- as the base game does with its proposal viewer for swapping bridge types.
	local ActionDescriptor = builtin.ActionDescriptor

	-- An action descriptor takes one ProposalViewer at most: a second one is a fatal
	-- assertion ("Must not specify more than 1 ProposalViewer", 2026-10-20, with Auto
	-- Bridges, which adds its bridge preview to the builder's descriptor the same way).
	-- Viewers are recognised by their constructor, whoever makes them; the first one in a
	-- descriptor stays, a second is left out (ours not added, another mod's refused while
	-- the descriptor is passed on to the wrappers after ours).
	local viewers = {}
	local ProposalViewer = builtin.ProposalViewer
	builtin.ProposalViewer = function(...)
		local node = ProposalViewer(...)
		if node ~= nil then
			viewers[node] = true
		end
		return node
	end
	local function holdsViewer(children)
		for __, child in ipairs(children) do
			if viewers[child] then
				return true
			end
		end
		return false
	end
	local loggedSecondViewer = false
	local function secondViewerLeftOut(by)
		if not loggedSecondViewer then
			loggedSecondViewer = true
			shared.log("a second preview in the builder left out (" .. by .. "): the game takes one")
		end
	end
	-- The same for EdgeRenderables: one at most ("Must not specify more than 1
	-- EdgeRenderable", fatal). Ours is left out of an action that already has one, and a
	-- second one added by a wrapper after ours is refused
	-- (docs/design/2026-10-24_cross-mod-compatibility.md).
	local renderables = {}
	local EdgeRenderable = builtin.EdgeRenderable
	builtin.EdgeRenderable = function(...)
		local node = EdgeRenderable(...)
		if node ~= nil then
			renderables[node] = true
		end
		return node
	end
	local function holdsRenderable(children)
		for __, child in ipairs(children) do
			if renderables[child] then
				return true
			end
		end
		return false
	end
	local loggedSecondRenderable = false
	local function secondRenderableLeftOut(by)
		if not loggedSecondRenderable then
			loggedSecondRenderable = true
			shared.log("a second line set in an action left out (" .. by .. "): the game takes one")
		end
	end
	builtin.ActionDescriptor = function(params, ...)
		-- the network overlay, while on, in every action (parallelism_overlay.lua); each
		-- action subscribes to it, to be redrawn when its view changes
		overlay.subscribe()
		-- the lines the mod draws in this action, all in one edge renderable (an action
		-- takes one at most, 2026-10-10: a second one crashed the game)
		local lines = {}
		local function addLines(list)
			for __, e in ipairs(list or {}) do
				lines[#lines + 1] = e
			end
		end
		if overlay.isOn() and params and params.children then
			addLines(overlay.lines())
		elseif overlay.builderView() and params and params.children and type(params.tool) == "string"
			and params.tool:find("construction-menu-", 1, true) == 1 then
			addLines(overlay.lines())
		end
		if injectPreview then
			injectPreview = false
			-- dev aid: a new plan drawn, and how long after it was made (only versions made
			-- by a plan: a cleared preview bumps it too)
			if preview.version ~= preview.drawnVersion then
				preview.drawnVersion = preview.version
				local now = planner.clockMs()
				if now and preview.plannedAt and preview.plannedVersion == preview.version then
					previewPerf.rendered = previewPerf.rendered + 1
					previewPerf.lagMs = previewPerf.lagMs + (now - preview.plannedAt)
					previewPerf.maxLagMs = math.max(previewPerf.maxLagMs, now - preview.plannedAt)
				end
			end
			if params and params.children and type(params.tool) == "string" and params.tool:find("construction-menu-", 1, true) == 1 then
				-- one at most: a second proposal viewer in an action crashes the game
				-- (only while it still matches the world: a preview kept past a build can name
				-- nodes that build removed, and redrawing it crashed the game)
				if preview.proposals[1] and not planner.refsStillThere(preview.refs) then
					clearPreview()
				end
				if preview.proposals[1] and shared.showPreview() then
					if holdsViewer(params.children) then
						secondViewerLeftOut("another mod's already there, ours")
					else
						params.children[#params.children + 1] = makeViewer(1)
					end
				end
				previewPerf.draws = previewPerf.draws + 1
				if preview.wireframe then
					addLines(planLines("wireframe", makeWireframe))
				elseif preview.refused and not preview.proposals[1] and shared.showPreview() then
					addLines(planLines("refused", makeRefused))
				end
				if SPIKE_SELECTOR and preview.builder == shared.STREET_BUILDER then
					-- experiment: does a script see the build click? A Selector is how the base
					-- game's own custom tools take clicks (a builtin: recipes of the mod's own
					-- crash the game in here). Result 2026-10-01: it sees every click (onSelect,
					-- mouse event types 0/1/2/8), but takes the input over: the road builder no
					-- longer drags or previews. Kept for a custom road tool.
					params.children[#params.children + 1] = builtin.Selector{
						onSelect = function(entity)
							shared.log("spike: selector onSelect " .. tostring(entity))
							return false
						end,
						onProcessMouseEvent = function(evt)
							-- everything but plain mouse moves
							if evt.xrel == 0 and evt.yrel == 0 then
								shared.log("spike: mouse event type " .. tostring(evt.type) .. ", button " .. tostring(evt.button)
									.. ", handled " .. tostring(evt.handled))
							end
							return false
						end,
					}
				end
			end
		end
		if #lines > 0 and params and params.children then
			if holdsRenderable(params.children) then
				secondRenderableLeftOut("ours")
			else
				params.children[#params.children + 1] = builtin.EdgeRenderable{ edges = lines, ignoreDepth = true }
			end
		end
		-- (another mod's wrapper after ours adding a second viewer or line set: refused)
		local children = params and type(params.children) == "table" and params.children or nil
		if children and getmetatable(children) == nil then
			setmetatable(children, { __newindex = function(t, k, v)
				if viewers[v] and holdsViewer(t) then
					secondViewerLeftOut("another mod's")
					return
				end
				if renderables[v] and holdsRenderable(t) then
					secondRenderableLeftOut("another mod's")
					return
				end
				rawset(t, k, v)
			end })
		end
		local result = ActionDescriptor(params, ...)
		if children and getmetatable(children) ~= nil then
			setmetatable(children, nil)
		end
		viewers = {}
		renderables = {}
		return result
	end

	-- dev aid: parallelismDump() in the console
	local ok, err = pcall(function()
		require("parallelism_dump.lua").install()
	end)
	if not ok then
		shared.log("dump tool not installed: " .. tostring(err))
	end

	shared.log("menu patch installed")
end

return patch
