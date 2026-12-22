local player = ...
local pn = ToEnumShortString(player)

local mods = SL[pn].ActiveModifiers
if SL.Global.GameMode == "Casual" then return end
if not mods.ColumnCues then return end

-- TODO: we shouldn't hardcode this and instead just pass if col is a mine directly.
local MINE_NOTE_TYPE = 4

local NormalizeColumnCues = function(columnCues)
	if columnCues == nil then return {} end
	for _, cue in ipairs(columnCues) do
		for _, col in ipairs(cue.columns) do
			col.isMine = (col.noteType == MINE_NOTE_TYPE)
			col.noteType = nil
		end
	end
	return columnCues
end

local ParseColumnCues = function(steps, player)
	if steps == nil then return {} end
	return NormalizeColumnCues(steps:GetColumnCues(SL.Global.ColumnCueMinTime, player))
end

local ParsePlayerColumnCues = function(playerActor)
	return NormalizeColumnCues(playerActor:GetColumnCues(SL.Global.ColumnCueMinTime))
end

local playerState = GAMESTATE:GetPlayerState(player)
local columnCues = {}

local numColumns = GAMESTATE:GetCurrentStyle():ColumnsPerPlayer()
local style = GAMESTATE:GetCurrentStyle(player)
local isRoutine = style:GetStyleType() == "StyleType_TwoPlayersSharedSides"
local width = style:GetWidth(player)
local colWidth = width / numColumns

local receptorYStandard = THEME:GetMetric("Player", "ReceptorArrowsYStandard")
local receptorYReverse = THEME:GetMetric("Player", "ReceptorArrowsYReverse")
local noteFieldMiddle = (receptorYStandard + receptorYReverse) / 2
local yReverseOffset = receptorYReverse - receptorYStandard
local baseLaneHeight = _screen.h - 80
local fadeTime = 0.15

-- Legacy fallback mapping for older ITGmania builds without Player:GetColumnCues().
-- Applies only NoteData turn mods; visual Flip/Invert are handled by ArrowEffects.GetXPos().
local GetNoteDataColumnMapping = function(player)
	local po = GAMESTATE:GetPlayerState(player):GetPlayerOptions("ModsLevel_Preferred")

	local shuffle = po:Shuffle() or po:SoftShuffle() or po:SuperShuffle() or po:HyperShuffle()
	local notes_inserted = (po:Wide() or po:Skippy() or po:Quick() or po:Echo() or
		po:BMRize() or po:Stomp() or po:Big() or po:Mines())
	local notes_removed = (po:Little() or po:NoMines() or po:NoHolds() or po:NoStretch() or
		po:NoHands() or po:NoJumps() or po:NoFakes() or
		po:NoLifts() or po:NoQuads() or po:NoRolls())

	if shuffle or notes_inserted or notes_removed or po:Backwards() then
		return nil
	end

	local left = po:Left()
	local right = po:Right()
	local mirror = po:Mirror()
	local udmirror = po:UDMirror()
	local lrmirror = po:LRMirror()
	local has_turn = left or right or mirror or udmirror or lrmirror

	if numColumns ~= 4 and numColumns ~= 8 then
		if not has_turn then
			return range(numColumns)
		else
			return nil
		end
	end

	local column_mapping = {1, 2, 3, 4}

	if left then
		column_mapping = {column_mapping[2], column_mapping[4], column_mapping[1], column_mapping[3]}
	end

	if right then
		column_mapping = {column_mapping[3], column_mapping[1], column_mapping[4], column_mapping[2]}
	end

	if mirror then
		column_mapping = {column_mapping[4], column_mapping[3], column_mapping[2], column_mapping[1]}
	end

	if udmirror then
		column_mapping = {column_mapping[1], column_mapping[3], column_mapping[2], column_mapping[4]}
	end

	if lrmirror then
		column_mapping = {column_mapping[4], column_mapping[2], column_mapping[3], column_mapping[1]}
	end

	if numColumns == 8 then
		for i=1,4 do
			column_mapping[4+i] = column_mapping[i] + 4
		end

		local swapCount = 0
		if mirror then swapCount = swapCount + 1 end
		if lrmirror then swapCount = swapCount + 1 end

		if swapCount % 2 == 1 then
			for i=1,4 do
				column_mapping[i] = column_mapping[i] + 4
				column_mapping[i+4] = column_mapping[i+4] - 4
			end
		end
	end

	return column_mapping
end

local playerActor = nil
local fieldAF = nil
local columnFrames = {}
local columnFlashes = {}
local countdownFrame = nil
local countdownText = nil
local activeCountdownCol = 1

local curIndex = 1
local updatedFirstTime = false
local breakTime = 0

local hasInitialized = false
local usingPlayerCues = false
local fallbackMapping = nil
local activeCueCols = nil
local activeCueEndTime = nil

local font = mods.ComboFont
if font == "Wendy" or font == "Wendy (Cursed)" then
	font = "Wendy/_wendy small"
else
	font = "_Combo Fonts/" .. font .. "/"
end

local ResolvePlayerActor = function()
	if playerActor ~= nil then return playerActor end
	local topScreen = SCREENMAN:GetTopScreen()
	if topScreen then
		local child = topScreen:GetChild("Player" .. pn)
		if child then
			playerActor = child
		end
	end
	return playerActor
end

local StopAllFlashes = function()
	for c = 1, numColumns do
		if columnFlashes[c] then
			columnFlashes[c]:stoptweening():diffuse(0, 0, 0, 0)
		end
	end
	if countdownText ~= nil then
		countdownText:stoptweening():diffuse(0, 0, 0, 0)
	end
	breakTime = 0
	activeCueCols = nil
	activeCueEndTime = nil
end

local MapColumn = function(colNum)
	if usingPlayerCues then
		return colNum
	end
	return fallbackMapping and fallbackMapping[colNum] or nil
end

local BuildCueColsMap = function(cue)
	local mapped = {}
	if cue == nil or cue.columns == nil then return mapped end

	for col_mine in ivalues(cue.columns) do
		local col = MapColumn(col_mine.colNum)
		if col and col >= 1 and col <= numColumns then
			mapped[col] = col_mine.isMine and true or false
		end
	end
	return mapped
end

local SameCueCols = function(a, b)
	if a == nil or b == nil then return false end
	for k, v in pairs(a) do
		if b[k] ~= v then return false end
	end
	for k, v in pairs(b) do
		if a[k] ~= v then return false end
	end
	return true
end

local TriggerCue = function(cue, scaledDuration, cueEndTime)
	-- Make sure there's still something to display after any potential scaling.
	if scaledDuration <= 2 * fadeTime then return end

	local newCols = BuildCueColsMap(cue)
	local firstCol = nil

	-- Clear any columns that were flashing from a superseded cue.
	if activeCueCols then
		for col, _ in pairs(activeCueCols) do
			if newCols[col] == nil and columnFlashes[col] then
				columnFlashes[col]:stoptweening():diffuse(0, 0, 0, 0)
			end
		end
	end

	for col = 1, numColumns do
		local isMine = newCols[col]
		if isMine ~= nil and columnFlashes[col] then
			if firstCol == nil then firstCol = col end
			columnFlashes[col]:playcommand("Flash", {
				duration=scaledDuration,
				isMine=isMine
			})
		end
	end

	if scaledDuration >= 5 and countdownText ~= nil and firstCol ~= nil then
		activeCountdownCol = firstCol
		breakTime = scaledDuration
		countdownText:stoptweening()
			:decelerate(fadeTime)
			:diffuse(Color.White)
			:settext(round(scaledDuration, 1))
			:playcommand("UpdateBreak")
	end

	if firstCol ~= nil then
		activeCueCols = newCols
		activeCueEndTime = cueEndTime
	end
end

local LoadColumnCues = function(resyncToCurTime)
	playerState = GAMESTATE:GetPlayerState(player)
	local pActor = ResolvePlayerActor()

	if pActor and pActor.GetColumnCues then
		usingPlayerCues = true
		fallbackMapping = nil
		columnCues = ParsePlayerColumnCues(pActor)
	else
		usingPlayerCues = false
		fallbackMapping = GetNoteDataColumnMapping(player)
		if fallbackMapping == nil then
			columnCues = {}
		else
			local steps = GetCurrentChartSteps(player)
			columnCues = ParseColumnCues(steps, player)
		end
	end

	if not resyncToCurTime then
		StopAllFlashes()
		curIndex = 1
		updatedFirstTime = false
		return
	end

	-- Re-sync curIndex after mid-song NoteData transforms (e.g., course/chart attacks)
	-- or when starting playback mid-chart in Practice Mode.
	local curTime = playerState:GetSongPosition():GetMusicSecondsVisible()
	local rate = SL.Global.ActiveModifiers.MusicRate
	if activeCueEndTime ~= nil and curTime >= activeCueEndTime then
		activeCueCols = nil
		activeCueEndTime = nil
	end

	local foundActiveCue = false
	curIndex = 1
	while curIndex <= #columnCues do
		local cue = columnCues[curIndex]
		local endTime = cue.startTime + cue.duration
		if endTime <= curTime then
			curIndex = curIndex + 1
		else
			local startTime = cue.startTime
			if curIndex == 1 and curTime < 0 then
				startTime = startTime + curTime
				updatedFirstTime = true
			end
			if startTime <= curTime then
				foundActiveCue = true
				local newCols = BuildCueColsMap(cue)
				local sameEndTime = activeCueEndTime ~= nil and math.abs(activeCueEndTime - endTime) <= 0.01
				if not (SameCueCols(activeCueCols, newCols) and sameEndTime) then
					StopAllFlashes()
					local remaining = (endTime - curTime) / rate
					TriggerCue(cue, remaining, endTime)
				end
				curIndex = curIndex + 1
			end
			break
		end
	end

	if not foundActiveCue and activeCueCols ~= nil then
		StopAllFlashes()
	end
end

local UpdateTransform = function(outerAF)
	if not fieldAF then return end
	playerState = GAMESTATE:GetPlayerState(player)
	local pActor = ResolvePlayerActor()
	local opts = playerState:GetCurrentPlayerOptions()

	local tilt = opts:Tilt()
	local skew = opts:Skew()
	local mini = opts:Mini()

	local reverseCol0 = (opts:GetReversePercentForColumn(0) or 0) > 0.5
	local reverseMult = reverseCol0 and -1 or 1

	local parent = outerAF:GetParent()
	local parentX = parent and parent:GetX() or 0
	local parentY = parent and parent:GetY() or 0
	local playerX = pActor and pActor:GetX() or GetNotefieldX(player)
	local playerY = pActor and pActor:GetY() or (_screen.cy + parentY)
	local centerY = playerY + noteFieldMiddle

	-- Match Player::PushPlayerMatrix (Player.cpp)
	local vanishX = scale(skew, 0.1, 1.0, playerX, _screen.cx)
	outerAF:vanishpoint(vanishX, centerY)

	-- Match Player::PlayerNoteFieldPositioner (Player.cpp)
	local tiltDegrees = scale(tilt, -1.0, 1.0, 30.0, -30.0) * reverseMult
	local miniZoom = scale(mini, 0.0, 1.0, 1.0, 0.5)
	local zoom = miniZoom
	local yOffset
	if tilt > 0 then
		zoom = zoom * scale(tilt, 0.0, 1.0, 1.0, 0.9)
		yOffset = scale(tilt, 0.0, 1.0, 0.0, -45.0) * reverseMult
	else
		zoom = zoom * scale(tilt, 0.0, -1.0, 1.0, 0.9)
		yOffset = scale(tilt, 0.0, -1.0, 0.0, -20.0) * reverseMult
	end

	if math.abs(zoom) < 0.01 then
		fieldAF:visible(false)
		return
	end
	fieldAF:visible(true)

	fieldAF:xy(playerX - parentX, (playerY - parentY) + noteFieldMiddle + yOffset)
	local oitgZoom = pActor and pActor.get_oitg_zoom_mode and pActor:get_oitg_zoom_mode()
	if oitgZoom then
		fieldAF:zoomx(zoom):zoomy(zoom)
	else
		fieldAF:zoom(zoom)
	end
	fieldAF:rotationx(tiltDegrees)

	local tiltScale = 1.0 + 0.5 * math.min(math.abs(tilt), 2.0)
	local heightScale = tiltScale / math.max(math.abs(miniZoom), 0.25)

	local tiny = opts:Tiny() or 0
	local colScale = math.min(math.pow(0.5, tiny), 1.0)
	local quadWidth = colWidth * colScale

	for c = 1, numColumns do
		local rx = ArrowEffects.GetXPos(playerState, c, 0)
		local ry = ArrowEffects.GetYPos(playerState, c, 0, yReverseOffset)
		local rz = ArrowEffects.GetZPos(playerState, c, 0)
		local isRev = (opts:GetReversePercentForColumn(c - 1) or 0) > 0.5

		-- Apply per-frame transforms to the untweened wrapper ActorFrame so active
		-- diffuse/sleep tweens on ColumnFlash never delay geometry updates.
		local frame = columnFrames[c]
		if frame then
			frame:zoomx(colScale):zoomy(heightScale)
			if isRev then
				frame:xy(rx, ry + quadWidth / 2):z(rz):rotationz(180)
			else
				frame:xy(rx, ry - quadWidth / 2):z(rz):rotationz(0)
			end
		end

		if countdownFrame and c == activeCountdownCol then
			local textY = isRev and (ry - quadWidth * 1.25) or (ry + quadWidth * 1.25)
			countdownFrame:xy(rx, textY):z(rz)
		end
	end
end

local Update = function(self, delta)
	UpdateTransform(self)

	local topScreen = SCREENMAN:GetTopScreen()
	if topScreen and topScreen.IsPaused and topScreen:IsPaused() then return end

	if curIndex <= #columnCues then
		local curTime = playerState:GetSongPosition():GetMusicSecondsVisible()
		local columnCue = columnCues[curIndex]
		local startTime = columnCue.startTime
		local duration = columnCue.duration
		local endTime = startTime + duration
		-- MusicSecondsVisible might be negative before the chart actually starts.
		-- In addition, sometimes charts might start on beat 0, and we still want to
		-- accurately display the first column cue. To do this, we just adjust the
		-- duration and start times of the first cue to account for this negative
		-- time.
		-- We only have to do this for the first column cue as the others should
		-- have accurate start times.
		-- TODO(teejusb): The timing for this seems to be off by a little bit. It's
		-- not toooo bad but see if we can make this more accurate.
		if curIndex == 1 and not updatedFirstTime and curTime < 0 then
			duration = duration - curTime
			startTime = startTime + curTime
			updatedFirstTime = true
		end
		if startTime <= curTime then
			-- Get the current music rate.
			-- Note that Lua files might change the rate mode so this might not be accurate.
			-- It's hard to handle that case since we don't exactly know when a file will apply a rate mod.
			local rate = SL.Global.ActiveModifiers.MusicRate
			local scaledDuration = duration / rate
			TriggerCue(columnCue, scaledDuration, endTime)
			curIndex = curIndex + 1
		end
	end
end

local fieldChildren = Def.ActorFrame{
	Name="ColumnCuesField",
	InitCommand=function(self)
		fieldAF = self
	end,
}

for columnIndex = 1, numColumns do
	fieldChildren[#fieldChildren + 1] = Def.ActorFrame{
		Name="Column" .. columnIndex,
		InitCommand=function(self)
			columnFrames[columnIndex] = self
		end,
		Def.Quad{
			Name="ColumnFlash",
			InitCommand=function(self)
				columnFlashes[columnIndex] = self
				self:diffuse(0, 0, 0, 0)
					:vertalign(top)
					:setsize(colWidth, baseLaneHeight)
					:fadebottom(0.333)
			end,
			FlashCommand=function(self, params)
				local flashDuration = params.duration
				local clr
				if params.isMine then
					clr = color("1,0,0,0.12")
				elseif isRoutine and pn == 'P2' then
					clr = color("1,0.4,1,0.12")
				else
					clr = color("0.3,1,1,0.12")
				end
				self:stoptweening()
					:decelerate(fadeTime)
					:diffuse(clr)
					:sleep(flashDuration - 2 * fadeTime)
					:accelerate(fadeTime)
					:diffuse(0, 0, 0, 0)
			end,
		},
	}
end

fieldChildren[#fieldChildren + 1] = Def.ActorFrame{
	Name="ColumnTextContainer",
	InitCommand=function(self)
		countdownFrame = self
	end,
	Def.BitmapText{
		Name="ColumnText",
		Font=font,
		Text="",
		InitCommand=function(self)
			countdownText = self
			self:zoom(0.5)
				:diffuse(0, 0, 0, 0)
				:horizalign(center)
		end,
		UpdateBreakCommand=function(self)
			-- if BreakTime == nil then BreakTime = 0 end
			if breakTime > 0.5 then
				breakTime = breakTime - 0.1
				if breakTime > 0.5 then
					self:sleep(0.1)
						:settext(round(breakTime))
						:queuecommand("UpdateBreak")
				else
					self:diffuse(0, 0, 0, 0)
				end
			else
				self:diffuse(0, 0, 0, 0)
			end
		end,
	},
}

local af = Def.ActorFrame{
	Name="ColumnCuesPerspective",
	InitCommand=function(self)
		self:fov(45)
		self:queuecommand("SetUpdate")
	end,
	OnCommand=function(self)
		hasInitialized = true
		ArrowEffects.Update()
		ResolvePlayerActor()
		LoadColumnCues(false)
		UpdateTransform(self)
	end,
	SetUpdateCommand=function(self)
		self:SetUpdateFunction(Update)
	end,
	DoneLoadingNextSongMessageCommand=function(self)
		-- In ScreenGameplay::Init, DoneLoadingNextSong fires before OnCommand
		-- while ScreenGameplay is still initializing; OnCommand handles song 1.
		if hasInitialized then
			LoadColumnCues(false)
		end
	end,
	NoteDataTransformedMessageCommand=function(self, params)
		if params and params.Player == player and hasInitialized then
			LoadColumnCues(true)
		end
	end,
	PlayingCommand=function(self)
		StopAllFlashes()
		LoadColumnCues(true)
	end,
	fieldChildren,
}

return af
