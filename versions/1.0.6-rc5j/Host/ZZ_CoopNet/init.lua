-- HadesConnect RC5b. Loaded by the companion mod, started by HC after Lua startup.
-- The native replay APIs remain in the game VM. Only transport and lifetime are adapted.
function HadesConnectCombat(rt)
  local net, sync = rt.net, rt.sync
  local link = { out={}, inbox={}, pos=1, seq=0, last=0, online=false }
  local game = _G
  local function log(msg) rt.log("combat248: "..tostring(msg)) end
  local function role()
    if link.online then return net:isHost() and "host" or "client" end
  end
  local function room()
    return CurrentRun and CurrentRun.CurrentRoom and CurrentRun.CurrentRoom.Name
  end
  function link:owns(name)
    return self.online and name and name ~= "" and name ~= "RoomPreRun"
      and not name:match("^DeathArea") and not CurrentDeathAreaRoom and name == room()
  end
  local function instance()
    local i=sync:roomInstance()
    if i and i.confirmed~=false and link:owns(i.room) then return i end
  end
  local function send(message, recipient)
    if not link:owns(room()) or type(message)~="string" or #message>12000 then return false end
    if #link.out>=1024 then log("send backlog full") return false end
    link.out[#link.out+1]="VS1 "..link.vm.." "..(recipient or "*").." "..message
    return true
  end
  function link:flush(now)
    local i=instance()
    if not i or now < (self.nextSend or 0) then return end
    self.nextSend=now+16
    for burst=1,4 do
      if #self.out==0 then break end
      local lines,size={},0
      for n=1,math.min(#self.out,64) do
        local line=self.out[n]
        local cost=#line+4+select(2,line:gsub('[%c"\\]',""))*5
        if size+cost>15500 then break end
        lines[n],size=line,size+cost
      end
      if #lines==0 then log("oversize combat message") table.remove(self.out,1)
      else
        local data={inst=i.token,room=i.room,lines=lines}
        local ok,err
        if net:isHost() then ok,err=net:sendEventTo(self.peer,"combat_net",data)
        else ok,err=net:sendEvent("combat_net",data) end
        if not ok then
          if err~="QUEUE_FULL" then log("send failed "..tostring(err)) end
          return
        end
        for n=1,#lines do table.remove(self.out,1) end
      end
    end
  end
  net:on("event",function(id,kind,data,from,cid)
    if kind~="combat_net" or not link.online or from~=link.peer or type(data)~="table" then return end
    local i=instance()
    local seq=net:isHost() and cid or id
    if not i or data.inst~=i.token or data.room~=i.room or (id==0)~=net:isHost()
      or type(seq)~="number" or seq<=link.last or type(data.lines)~="table" or #data.lines>64 then return end
    link.last=seq
    for _,line in ipairs(data.lines) do
      if type(line)=="string" and #line<=12400 and line:match("^VS1 [%w%-]+ [%w%-%*]+ ") and #link.inbox<1024 then
        link.inbox[#link.inbox+1]=line
      end
    end
  end)
  local function poll()
    local line=link.inbox[link.pos]
    if line then link.pos=link.pos+1 else link.inbox,link.pos={},1 end
    return line
  end
  local function stats()
    return {Role=role(),PeerKnown=link.online,PeerSession=link.session,Peer=link.peer}
  end
  -- Install hooks in the game namespace only when needed. Call the saved original offline.
  local env={NetSend=send,NetPoll=poll,NetLog=log,NetRole=role,NetStats=stats,
    NetVmIdentity=function() return link.vm end,NetPeerButtons=false,NetPeerPressed=false,NetPeerStick=false,
    CoopNetProtectedCall=function(_,fn,...) return pcall(fn,...) end,
    CoopNetDiagnostic=function(k,e) log(k.." "..tostring(e and e.error)) end}
  local function install(_,key,value)
    local prev=game[key]
    if type(value)=="function" and type(prev)=="function" and not key:match("^CoopNet") then
      game[key]=function(...)
        if link:owns(room()) then return value(...) end
        return prev(...)
      end
    elseif key:match("^CoopNet") then rawset(env,key,value)
    else game[key]=value end
  end
  setmetatable(env,{__index=game,__newindex=install})
  for _,name in ipairs({"OnWeaponFired","OnWeaponCharging","OnWeaponChargeCanceled","OnProjectileDeath",
      "OnHit","OnEffectApply","OnEffectCleared","OnDodge","OnTouchdown","OnSpawn","OnRamWeaponComplete","OnWeaponFailedToFire"}) do
    local register=game[name]
    if type(register)=="function" then
      rawset(env,name,function(args)
        local cb=args[#args]
        if type(cb)=="function" then args[#args]=function(...)
          if link:owns(room()) then return cb(...) end
        end end
        return register(args)
      end)
    end
  end
  local _ENV=env
  local function Role() return role() end
  -- ------------------------------------------------------------ in-game state

local function IsPlaced(id)
    local at = GetLocation({ Id = id })
    return at ~= nil and type(at.X) == "number" and type(at.Y) == "number"
end

local function Describe(hero)
    if hero == nil then
        return "none"
    end

    local id = hero.ObjectId
    if id == nil then
        return "no unit"
    end

    local at = GetLocation({ Id = id })
    if at == nil or type(at.X) ~= "number" or type(at.Y) ~= "number" then
        return "id " .. tostring(id) .. " unplaced"
    end

    return string.format("id %s at %.0f,%.0f hp %s", tostring(id), at.X, at.Y, tostring(hero.Health))
end

-- Watching the second player, and nothing more.
--
-- Two wrong answers were tried here and both are worth remembering.
--
-- The first cleared Hero2.ObjectId whenever the unit was missing. Changing room
-- destroys bodies for a moment, so the link was cut for good and every room
-- after the first was played by one character. The log line "p2 no unit" read
-- like a report and was in fact the consequence of that line.
--
-- The second built a body directly with CoopCreatePlayerUnit. That call is only
-- half the job: the co-op mod does it inside CoopPlayers.InitCoopUnit and then
-- equips weapons, clears the frozen/blocked-input flags and marks the unit
-- friendly (GameModifed.SetupAdditional). A body made without that half slides
-- around without a walk animation and cannot swing - exactly what was seen on
-- screen. Building it here also hid the real cause: the mod refuses to set the
-- second player up while it counts him dead, and nothing in the mod ever clears
-- that flag.
--
-- So this now only says what is true, loudly enough to act on.
local complainedAt = 0

local function WatchSecondPlayer(second)
    if second == nil or CurrentRun == nil or CurrentRun.CurrentRoom == nil then
        return
    end

    if second.ObjectId ~= nil and IsPlaced(second.ObjectId) then
        return
    end

    local now = _worldTime or 0

    if not second.IsDead then
        if now - complainedAt >= 5.0 then
            complainedAt = now
            NetLog("heroes: second player has no body yet")
        end
        return
    end

    if now - complainedAt >= 5.0 then
        complainedAt = now
        NetLog("heroes: second player is counted dead and has no body")
    end
end

-- Letting the dead second player back in - but only at the one moment it helps.
--
-- The co-op mod sets IsDead on the second player in three places and clears it
-- in none, and it only ever builds him a body while entering a room. Clearing
-- the flag at any other time is worse than useless: the mod then counts him
-- among the living, waits for him to pick the exit door - and he cannot, having
-- no body. Measured: the first player stood at the door and the room would not
-- change.
--
-- So the flag is cleared as the next map loads, which is exactly when the mod
-- walks its list of living heroes and calls CoopPlayers.InitCoopUnit for each.
local function LetSecondPlayerBackIn()
    if CurrentRun == nil then
        return
    end

    local second = rawget(CurrentRun, "Hero2")
    if second == nil or not second.IsDead then
        return
    end

    second.IsDead = false
    NetLog("heroes: second player was dead, letting him into the next room")
end

-- ----------------------------------------------- своё тело напарника

-- Тело напарника без чужого мода.
--
-- `_PlayerUnit` лежит в `Content/Game/Units/PlayerUnits.sjson` обычными данными
-- юнита, и штатный `SpawnUnit` ставит его как любого другого. Запрета на второе
-- такое тело нет: `DebugAssert "Too many _PlayerUnit objects on map!"`
-- (`RoomManager.lua:2242`) считает только объекты, расставленные КАРТОЙ, а не
-- созданные скриптом. Замерено в живой игре: `spawnunit ok=true res=1000002`,
-- два Загрея на кадре `out/свой-сосед-002006.png`, тело едет
-- 5998,4346 -> 6188,4251 -> 6362,4129.
--
-- Дальше телу нужна та же доводка, что игра делает своему герою в
-- `SetupHeroObject` (`RoomManager.lua:2245+`): привязать таблицу героя к
-- объекту, взять в команду игрока, выдать оружие, пересчитать дары. Без неё
-- тело скользит без анимации ходьбы и не машет оружием.
--
-- Пока рядом стоит чужой мод, эта ветка молчит: он делает своё тело сам, и два
-- тела на одного напарника дали бы трёх Загреев в кадре.
-- Всё новое здесь живёт в ОДНОЙ локальной таблице, а не отдельными `local`.
--
-- Lua 5.2 держит не больше 200 локальных на функцию, и главное тело этого файла
-- у предела (207 объявлений). Семь новых `local` уронили разбор ЦЕЛИКОМ:
-- `too many local variables (limit is 200) in main function` на строке 5779, мод
-- не написал ни строки, и снаружи это выглядело как «зависла загрузка».
-- Разбор — `games/hades/findings/предел-локальных-в-init.md`. Перед
-- развёртыванием файл проверяется `scratchpad\luacheck.exe` — тот же Lua 5.2.
local Buddy = { Enabled = true, LastTry = 0, Id = nil, Room = nil, Marker = nil, Moving = false,
    Weapon = nil, LastHit = 0 }

function Buddy.ForkIsHere()
    return CoopPlayers ~= nil or CoopCreatePlayerUnit ~= nil
end

-- Оружие напарника при сборке тела. Правда о нём - у его копии: она сообщает
-- своё сообщением `M` (`Buddy.OnWeapon`). Пока сообщения не было - как раньше,
-- «первое оружие, которого нет у меня».
function Buddy.WeaponName()
    if Buddy.PartnerWeapon ~= nil then
        return Buddy.PartnerWeapon
    end

    if WeaponSets ~= nil and WeaponSets.HeroMeleeWeapons ~= nil then
        local mine = CurrentRun ~= nil and CurrentRun.Hero ~= nil and CurrentRun.Hero.Weapons or nil
        for _, name in ipairs(WeaponSets.HeroMeleeWeapons) do
            if mine == nil or not mine[name] then
                return name
            end
        end
        return WeaponSets.HeroMeleeWeapons[1]
    end
    return nil
end

-- Подменять `CurrentRun.Hero` при сборке тела НЕЛЬЗЯ — теряется свой герой.
--
-- Поле виртуальное: `rawget(CurrentRun, "Hero")` отдаёт nil (это записано в
-- граблях проекта), поэтому «сохранить и вернуть» возвращало не героя, а пустоту.
-- Замерено на второй машине: после сборки соседа `WHO hero=1000001
-- hero2=1000001` при телах `1000001` (наш сосед) и `40000` (герой карты) — её
-- собственный герой остался ничьим, и мод повёл по сети не то тело.
--
-- Доводка героя тут и не нужна: тело ходит и бьёт без неё (ходьба замерена
-- 1751 px, удар — `hp 92 -> 0`), а всё, что она давала, отнимало ведение.
function Buddy.WithHero(hero, fn)
    local ok, err = pcall(fn)
    if not ok then
        NetLog("buddy: setup failed: " .. tostring(err))
    end
    return ok
end

function Buddy.SetupBody(hero, unit)
    hero.ObjectId = unit

    AttachLua({ Id = unit, Table = hero })
    AddToGroup({ Id = unit, Name = "HeroTeam" })

    hero.InvulnerableFlags = {}
    hero.FreezeInputKeys = {}
    hero.DisableCombatControlsKeys = {}
    hero.ActiveEffects = {}
    hero.Frozen = false
    hero.Mute = false
    hero.Reloading = false
    hero.ComboCount = 0
    hero.ComboReady = false

    -- `SetHeroProperties` здесь звать НЕЛЬЗЯ — она отнимает у тела ведение.
    --
    -- Замерено бисектом в живой игре, по одному шагу доводки на прогон:
    --   чистое тело из `SpawnUnit`      : Move ведёт, 1894 -> 2277 за 2 с;
    --   + AddToGroup "HeroTeam"         : ведёт, 2300 -> 1898;
    --   + SetHeroProperties (ok=true)   : СТОИТ, 1793 -> 1793.
    -- Она делает юнита героем для движка, а героя `Move` не водит вовсе — это
    -- же записано в граблях проекта. Скорость шага задаёт сам `Move`, так что
    -- терять тут нечего.
    -- SetHeroProperties(CurrentRun)

    -- Стрелы своего же напарника не должны от него отскакивать, а враги -
    -- выбирать его целью наравне с игроком.
    SetUnitProperty({ DestinationId = unit, Property = "FriendlyToPlayer", Value = true })
    -- Only the locally controlled owner collects native loot/ammunition.
    SetUnitProperty({ DestinationId = unit, Property = "Magnetism", Value = 0 })
end

function Buddy.Ensure()
    if not Buddy.Enabled or Buddy.ForkIsHere() or Buddy.leaving then
        return
    end

    if CurrentRun == nil or CurrentRun.CurrentRoom == nil then
        return
    end

    -- Свой герой берётся у КАРТЫ, а не из `CurrentRun.Hero`.
    --
    -- Поле виртуальное и отдаёт героя текущей корутины: на второй машине оно
    -- после сборки соседа показывало самого соседа (`WHO hero=1000001
    -- hero2=1000001`), и мод рассказывал по сети не о том теле. Карта же ставит
    -- ровно одного `_PlayerUnit` — он и есть свой герой; наш сосед из этого
    -- списка исключается по своему id.
    local mineId = nil

    for _, id in ipairs(GetIdsByType({ Name = "_PlayerUnit" }) or {}) do
        if id ~= Buddy.Id and IsPlaced(id) then
            mineId = mineId or id
        end
    end

    local mine = CurrentRun.Hero
    if mineId == nil or mine == nil then
        return
    end

    -- Своё тело опознаётся по СВОЕМУ id и своей комнате, а не по «место занято».
    --
    -- `IsPlaced(Hero2.ObjectId)` — негодная проверка: таблица `Hero2` уезжает в
    -- сохранение вместе с забегом, и на новой карте её старый `ObjectId`
    -- достаётся кому угодно. Замерено в живой игре: `heroes: p2 id 1000001`
    -- рядом с `acts: p1 ZagreusIdle | p2 EnemyWretchThugIdle` — по сети возили
    -- врага, а не напарника, и координаты при этом сходились с обеих копий.
    -- Тот же класс, что «координаты совпали — значит тот же персонаж».
    if CurrentRun.CurrentRoom ~= Buddy.Room then
        Buddy.Room = CurrentRun.CurrentRoom
        Buddy.Id = nil
        Buddy.replayCharges = nil
    end

    -- И комнаты мало: в Доме `CurrentRun.CurrentRoom` остаётся комнатой умершего
    -- забега, карта меняется, а сброса нет. Замерено 27.09 у второй: после
    -- смерти `Hero2.ObjectId=1000001`, а движок под этим id держит Никту
    -- (`GetName = NPC_Nyx_01`, `_PlayerUnit` на карте один) - мод водил её как
    -- напарника. Чьё тело - говорит движок.
    local buddy = rawget(CurrentRun, "Hero2")
    if buddy ~= nil and Buddy.Id ~= nil and buddy.ObjectId == Buddy.Id and IsPlaced(Buddy.Id)
        and GetName({ Id = Buddy.Id }) == "_PlayerUnit" then
        return
    end

    -- Комната собирается не мгновенно, и без выдержки попытка повторяется
    -- каждый такт насоса - в логе это выглядит как поток одинаковых строк.
    local now = _worldTime or 0
    if now - Buddy.LastTry < 2.0 then
        return
    end
    Buddy.LastTry = now

    local unit = SpawnUnit({ Name = "_PlayerUnit", Group = "Standing", DestinationId = mineId })
    if unit == nil then
        NetLog("buddy: SpawnUnit gave nothing")
        return
    end

    if buddy == nil then
        local weapon = Buddy.WeaponName()
        Buddy.Weapon = weapon
        buddy = CreateNewHero(nil, { WeaponName = weapon })
        buddy.InvulnerableFlags = {}
        buddy.FreezeInputKeys = {}
        buddy.DisableCombatControlsKeys = {}
        buddy.ActiveEffects = {}
        NetLog("buddy: fresh hero table, weapon " .. tostring(weapon))
    end

    Buddy.WithHero(buddy, function() Buddy.SetupBody(buddy, unit) end)

    Buddy.Id = unit
    Buddy.Room = CurrentRun.CurrentRoom
    CurrentRun.Hero2 = buddy

    local p = GetLocation({ Id = unit })
    NetLog(string.format("buddy: OUR body %s at %.0f,%.0f (hero %s at %s)", tostring(unit), p and p.X or 0,
        p and p.Y or 0, tostring(mineId), tostring(IsPlaced(mineId))))

    Buddy.WalkIn(unit, p, mineId)
end

-- ТЕЛО НАПАРНИКА ЗАХОДИТ В КОМНАТУ ТАК ЖЕ, КАК ИГРА ЗАВОДИТ ГЕРОЯ.
--
-- Заказчик: «на экране второго нет персонажа, нет камеры». Замерено 27.09 на
-- пяти комнатах подряд: во второй, третьей и пятой тело второй не шло от стика
-- (`2335,8826 → 2335,8826`, `6736,5290 → 6735,5289`). Причина - здесь: тело
-- напарника рождается в точке, где стоит свой герой, а это стартовая точка
-- входа, и она бывает в непроходимом месте. Игра сама пишет об этом в
-- `RoomEntranceStandard` («could be sitting on top of impassibility») и заводит
-- героя внутрь `MoveHeroToRoomPosition` (`RoomPresentation.lua`): гасит
-- столкновения, `Move` к `HeroEndPoint`, ждёт `NotifyWithinDistance`, включает
-- столкновения обратно. Тело напарника этого не проходило, `Move` из
-- непроходимой точки его не выводил (`MOVETEST +1s at 6736,5290`, а `Teleport`
-- на те же +40 срабатывал), и сообщение `Q` возвращало туда же собственное тело
-- второй копии. Проверено вручную на живой паре: после такого захода тело второй
-- пошло от стика сразу, `6516,5154 → 6140,5188`.
--
-- Заводим только тело, родившееся у входа (ближе `WALK_IN_NEAR` к точке входа):
-- тело, пересобранное посреди комнаты, назад к двери вести нельзя.
Buddy.WALK_IN_NEAR = 900
Buddy.BESIDE = 120    -- px; насколько второй игрок стоит дальше первого по направлению входа

function Buddy.WalkIn(unit, at, heroId)
    -- В Доме Аида точка входа - у комнаты Дома, а не у комнаты умершего
    -- забега: игра ставит её в `CurrentDeathAreaRoom.HeroEndPoint`
    -- (`GatherRoomPresentationObjects`, `RoomPresentation.lua:1695-1699`).
    -- Замерено 27.09 во дворе: зеркало второй осталось в проёме двери
    -- `4881,4191`, `Move` его не сдвигал (`drive body ... at 4881,4191` пять
    -- раз подряд), и `Q` держала там же её собственное тело.
    local room = CurrentDeathAreaRoom or (CurrentRun ~= nil and CurrentRun.CurrentRoom or nil)
    local dest = room ~= nil and room.HeroEndPoint or nil
    if unit == nil or dest == nil or at == nil then
        return
    end

    -- Зеркало идёт за точками своего хозяина (`P`), заводить его некому:
    -- вторая сама встаёт рядом (`Buddy.StepAside`), зеркало приезжает следом.
    if not Buddy.HOST_DRIVES then
        return
    end

    local target = GetLocation({ Id = dest })
    if target == nil or type(target.X) ~= "number" then
        return
    end

    local dx, dy = target.X - at.X, target.Y - at.Y
    if dx * dx + dy * dy > Buddy.WALK_IN_NEAR * Buddy.WALK_IN_NEAR then
        return
    end

    -- ВТОРОЙ ИГРОК ВСТАЁТ РЯДОМ, А НЕ В ТУ ЖЕ ТОЧКУ.
    --
    -- Заказчик увидел это как «один персонаж на экране»: замерено 27.09 -
    -- `mine=40000@4957,3203 partner=1000004@4957,3203` у обеих копий. Точка
    -- входа у комнаты одна (`HeroEndPoint`), игра рассчитана на одного героя,
    -- и оба тела приходили в неё. Второму место даём на `BESIDE` дальше по
    -- направлению входа, вглубь комнаты. Назад по пути входа пробовали:
    -- замерено 27.09 в A_Combat05, точка `4842,3261` пришлась на порог двери,
    -- тело туда дошло с выключенными столкновениями и больше не сдвинулось от
    -- стика. Тело второго игрока - это зеркало у хозяина; у второй копии её
    -- собственное тело приведёт туда же поправка `Q`, а зеркало хозяина у неё
    -- идёт в саму точку входа.
    local goal = dest
    local mark = nil
    local back = math.sqrt(dx * dx + dy * dy)
    local ux, uy = nil, nil

    if back > 30 then
        ux, uy = dx / back, dy / back
    else
        -- Зеркало родилось уже в точке входа - пути нет, направления тоже.
        -- Замерено 27.09: `RoomSecret02` и `A_Combat04`, `beside false`, тела
        -- снова в одной точке. Тогда берём, куда смотрит свой герой: после
        -- входа он повёрнут вглубь комнаты. Угол игры: 0 - по +X, 90 - по +Y
        -- (замерено: стик `0,30000` даёт `angle 90`).
        -- Свой герой - `heroId` от вызывающего: `MyHero` объявлена ниже по
        -- файлу и отсюда читалась бы как пустая глобальная.
        local okA, angle = pcall(GetAngle, { Id = heroId })
        angle = okA and tonumber(angle) or nil
        if angle ~= nil then
            ux, uy = math.cos(math.rad(angle)), math.sin(math.rad(angle))
        end
    end

    if Role() == "host" and ux ~= nil then
        local ok, spawned = pcall(SpawnObstacle, {
            Name = "InvisibleTarget",
            Group = "Standing",
            DestinationId = dest,
            OffsetX = ux * Buddy.BESIDE,
            OffsetY = uy * Buddy.BESIDE,
        })
        if ok and spawned ~= nil then
            mark = spawned
            goal = spawned
        end
    end

    thread(function()
        pcall(SetUnitProperty, { DestinationId = unit, Property = "CollideWithObstacles", Value = false })
        pcall(SetUnitProperty, { DestinationId = unit, Property = "CollideWithUnits", Value = false })
        pcall(Move, { Id = unit, DestinationId = goal, SuccessDistance = 32, StopAtEnd = true })

        local notify = "CoopNetBuddyWalkIn" .. tostring(unit)
        NotifyWithinDistance({ Id = unit, DestinationId = goal, Distance = 45, Notify = notify, Timeout = 5.0 })
        waitUntil(notify)

        pcall(Stop, { Id = unit })
        pcall(SetUnitProperty, { DestinationId = unit, Property = "CollideWithObstacles", Value = true })
        pcall(SetUnitProperty, { DestinationId = unit, Property = "CollideWithUnits", Value = true })

        if mark ~= nil then
            pcall(Destroy, { Id = mark })
        end

        local now = GetLocation({ Id = unit })
        NetLog(string.format("buddy: walked %s into the room like the hero does, %.0f,%.0f -> %s,%s (beside %s)",
            tostring(unit), at.X, at.Y, tostring(now and math.floor(now.X)), tostring(now and math.floor(now.Y)),
            tostring(mark ~= nil)))
    end)
end

-- Соседа ведёт МОД, а не движок.
--
-- Пока второго игрока заводил чужой мод, его тело двигал сам движок: нажатия
-- напарника клались в призрачный пад, и дальше всё делала игра. Своего второго
-- игрока в движке нет — сосед это юнит с обликом Загрея, — и пад его слота не
-- водит никого: замерено, `aim: theirs stick -10747,-30141` у хозяина есть, а
-- тело стоит на месте четыре строки `heroes:` подряд.
--
-- Ведём так же, как мод водит зеркала врагов: `Move` за невидимой меткой.
-- `Teleport` не годится — он локомоцию не запускает вовсе, тело скользит без
-- шага. Приказ переиздаётся каждый такт: доехавшее до метки тело глохнет.
Buddy.DEBUG_WALK = false -- 03.10 (true - при отладке): строки `walk-dbg:` (владелец / цель / тело / клип) при отладке ходьбы
Buddy.WALK = 300      -- px; насколько метка ставится впереди тела
Buddy.SPEED = 320     -- скорость, с которой тело идёт к метке
Buddy.DEADZONE = 9000 -- единиц стика; ниже этого считаем, что напарник стоит

function Buddy.Drive()
    -- Тело второй ведёт её копия (`P`), см. `Buddy.HOST_DRIVES`.
    if not Buddy.HOST_DRIVES or not Buddy.Enabled or NetPeerStick == nil or Role() ~= "host" then
        return
    end

    local sx, sy = NetPeerStick()
    sx = tonumber(sx) or 0
    sy = tonumber(sy) or 0

    local len = math.sqrt(sx * sx + sy * sy)

    local id = Buddy.Id
    if id == nil or not IsPlaced(id) then
        -- Наблюдение: стик напарника отклонён, а вести некого.
        local t = _worldTime or 0
        if len >= Buddy.DEADZONE and t - (Buddy.DriveLogAt or 0) >= 1.0 then
            Buddy.DriveLogAt = t
            NetLog("buddy: stick " .. math.floor(sx) .. "," .. math.floor(sy) .. " but no body to drive (id " .. tostring(id) .. ")")
        end
        return
    end

    if len < Buddy.DEADZONE then
        if Buddy.Moving then
            pcall(Stop, { Id = id })
            Buddy.Moving = false
        end
        return
    end

    local at = GetLocation({ Id = id })
    if at == nil or type(at.X) ~= "number" then
        return
    end

    if Buddy.Marker == nil or not IsPlaced(Buddy.Marker) then
        local ok, spawned = pcall(SpawnObstacle, {
            Name = "InvisibleTarget",
            Group = "Standing",
            DestinationId = id,
            OffsetX = 0,
            OffsetY = 0,
        })

        if not ok or spawned == nil then
            return
        end

        Buddy.Marker = spawned
    end

    local wantX = at.X + sx / len * Buddy.WALK
    local wantY = at.Y + sy / len * Buddy.WALK

    local mark = GetLocation({ Id = Buddy.Marker })
    if mark ~= nil and type(mark.X) == "number" then
        pcall(Teleport, {
            Id = Buddy.Marker,
            DestinationId = Buddy.Marker,
            OffsetX = wantX - mark.X,
            OffsetY = wantY - mark.Y,
        })
    end

    local okMove, errMove = pcall(Move, { Id = id, DestinationId = Buddy.Marker, Speed = Buddy.SPEED })
    Buddy.Moving = true

    -- Наблюдение: раз в секунду, пока стик напарника отклонён, - куда ведём.
    -- Заказчик: «на втором экране нет персонажа»; замерено 27.09 - в третьей
    -- комнате ввод второй доходит до хозяина, а зеркало стоит, и сообщение `Q`
    -- возвращает её собственное тело на место зеркала.
    local t = _worldTime or 0
    if t - (Buddy.DriveLogAt or 0) >= 1.0 then
        Buddy.DriveLogAt = t
        local m2 = GetLocation({ Id = Buddy.Marker })
        NetLog(string.format("buddy: drive body %s at %.0f,%.0f -> marker %s at %s,%s move=%s %s",
            tostring(id), at.X, at.Y, tostring(Buddy.Marker),
            tostring(m2 and math.floor(m2.X)), tostring(m2 and math.floor(m2.Y)),
            tostring(okMove), tostring(errMove)))
    end
end

-- Удар соседа: его кнопку нажимает человек на своей копии, бьёт мод здесь.
--
-- Раньше нажатия напарника ложились в призрачный пад, и удар играл сам движок —
-- второго игрока ему давал чужой мод. Теперь пада нет, значит взмах проигрываем
-- тем же вызовом, каким мод отыгрывает выстрелы зеркальных врагов:
-- `FireWeaponFromUnit` (`EnemyAI.lua:2408` работает и снаружи потока ИИ).
Buddy.ATTACK_BIT = 4    -- кнопка X в маске напарника: замерено `buttons=00000004`
Buddy.HIT_GAP = 0.45    -- с; чаще этого взмах не начинают
Buddy.REACH = 220       -- px; дальше этого удар не достаёт

Buddy.SPECIAL_BIT = 8  -- кнопка Y: особый удар оружия
Buddy.CAST_BIT = 2     -- кнопка B: бросок (камень крови)
Buddy.CAST_REACH = 900 -- px; бросок летит к врагу в этом радиусе
-- Выстрелы - выстрелами владельца с точкой прицела (`Buddy.InstallShotRelay`);
-- ветка по кнопкам ниже осталась на случай отката.
Buddy.AIM_RELAY = true

-- Удар, особый удар и бросок напарника играются на ОБЕИХ копиях.
--
-- Здесь стояло `Role() ~= "host"`: у второй копии зеркало хозяина не стреляло
-- вовсе - замерено 28.09, за ночь у второй ни одной строки `partner swings`,
-- на её экране хозяин только играл клип выстрела, а стрела не летела. То же с
-- броском второй у хозяина: клип `p2 ZagreusRangedWeapon_Fire` есть, камня
-- нет. Урона зеркало не наносит ни у кого (обёртка `Damage` отбрасывает удары
-- зеркала), камень его броска не падает подбираемым (`Buddy.InstallCastGuard`).
function Buddy.WatchShot(id, shot)
  if link.token == nil then return end
  if shot.serial == nil or shot.fxWatched then return end
  local visual = rt.features and rt.features.heroFx and rt.features.heroFx.visual
  if not visual then return end
  local kinds = {
    GunWeapon = "gun",
    GunGrenadeToss = "bomb",
    SpearWeaponThrow = "spear",
    SpearWeaponThrowReturn = "return",
    BowWeapon = "bow",
    BowSplitShot = "split",
    ShieldThrow = "shield"
  }
  local kind = kinds[shot.weapon]
  if not kind then return end
  if Buddy.fxWatch == nil or Buddy.fxWatch.token ~= link.token then
    Buddy.fxWatch = { token = link.token, rt = rt, fly = {}, waiting = {}, hits = {}, visual = visual }
  end
  local w = Buddy.fxWatch
  w.waiting[#w.waiting + 1] = { shot = shot, id = id, kind = kind, at = (_worldTime or 0) * 1000 }
  while #w.waiting > 24 do
    table.remove(w.waiting, 1)
  end
  shot.fxWatched = true
end

function Buddy.FinishShot(shot)
  shot.fxFinished = true
  if not Buddy.fxWatch then return end
  local w = Buddy.fxWatch
  for i = #w.fly, 1, -1 do
    local r = w.fly[i]
    if r.shot == shot
      or (shot.weapon == "SpearWeaponThrowReturn" and r.kind == "spear" and r.shot and r.shot.serial and shot.serial and r.shot.serial < shot.serial) then
      if w.visual and w.visual.drop then w.visual.drop(w, i) end
    end
  end
end

function Buddy.TickWatch()
	local h = Buddy.fxWatch
	if not h or h.token ~= link.token then return end
	local now = (_worldTime or 0) * 1000
	if h.waiting then
		local retained = {}
		local i = 1
		while i <= #h.waiting do
			local rec = h.waiting[i]
			if rec and not rec.fxFinished and rec.id == Buddy.Id then
				local shot = rec.shot
				if shot then
					local age = now - rec.at
					if age >= 0 and age < 200 then
						if not shot.fxFinished then
							retained[#retained + 1] = rec
						end
					elseif age >= 200 and age <= 1200 then
						if not shot.fxFinished and not rec.launched then
							rec.launched = true
							local angle = shot.frame and shot.frame.angle or 0
							local launched = h.visual.launch(h, link.peer, rec.id, rec.kind, angle, shot.x, shot.y, now)
							if launched then
								launched.shot = shot
								NetLog("fx fallback " .. shot.weapon .. "/" .. tostring(shot.serial))
							end
						end
					end
				end
			end
			i = i + 1
		end
		h.waiting = retained
	end
	h.visual.tick(h, now)
end

function Buddy.ResetWatch()
	local h = Buddy.fxWatch
	Buddy.fxWatch = nil
	if h then h.visual.clear(h) end
end

function Buddy.ClearHitFx(all)
    local list = Buddy.hitFx or {}
    local now = _worldTime or 0
    for i = #list, 1, -1 do
        local r = list[i]
        if all or now >= r.untilAt then
            pcall(Destroy, {Id = r.id})
            table.remove(list, i)
        end
    end
end

function Buddy.HitAnchor(event, args, id)
    if event.name ~= "HitSparkEnemyDamaged" or event.action ~= "C" or event.key == "@" or event.key:sub(1, 1) == "~" then
        return id
    end
    if id and IsPlaced(id) then
        return id
    end
    if type(args) ~= "table" then
        return nil
    end
    local x,y,age=args.CoopX,args.CoopY,(_worldTime or 0)-event.at
    if type(x) ~= "number" or type(y) ~= "number" or type(age) ~= "number" then
        return nil
    end
    if x ~= x or y ~= y or age ~= age then
        return nil
    end
    if math.abs(x) >= 100000 or math.abs(y) >= 100000 or age < 0 or age >= 0.30 then
        return nil
    end
    if not Buddy.hitFx then
        Buddy.hitFx = {}
    end
    if #Buddy.hitFx >= 16 then
        return nil
    end
    local anchor = SpawnObstacle({Name = "BlankObstacle", Group = "Standing", LocationX = args.CoopX, LocationY = args.CoopY, TriggerOnSpawn = false})
    if type(anchor) == "number" and anchor > 0 then
        Buddy.hitFx[#Buddy.hitFx + 1] = {id = anchor, untilAt = (_worldTime or 0) + 0.3}
        return anchor
    end
    return nil
end

function Buddy.LoadAssist(name)
  if name ~= "DusaSummon"
    or not CurrentRun
    or not CurrentRun.CurrentRoom
    or Buddy.assistRoom == CurrentRun.CurrentRoom
  then
    return
  end
  local ok, result = pcall(LoadPackages, { Name = "DusaSummon" })
  if ok and result ~= false then
    pcall(PreLoadBinks, { Names = { "NPC_DusaIdle_Bink", "NPC_DusaIdleWorking_Bink" } })
    Buddy.assistRoom = CurrentRun.CurrentRoom
  end
end

function Buddy.AssistVisual(unit, attack)
  if Role() == "client"
    and type(unit) == "table"
    and (unit.Name == "DusaSummon" or unit.Name == "TrainingMeleeSummon")
    and unit.ObjectId ~= nil
    and IsPlaced(unit.ObjectId)
    and not unit.IsDead then
    if not unit.hcAssistShown then
      unit.hcAssistShown = true
      pcall(SetAlpha, { Id = unit.ObjectId, Fraction = 1, Duration = 0, CoopNetEcho = true })
      if unit.Name == "DusaSummon" then
        pcall(SetAnimation, { Name = "NPCDusaIdle", DestinationId = unit.ObjectId, CoopNetEcho = true })
      end
    end
    if unit.Name == "DusaSummon" and attack then
      pcall(SetAnimation, { Name = "NPCDusaAttack", DestinationId = unit.ObjectId, CoopNetEcho = true })
    end
  end
end
function Buddy.Attack()
    if not Buddy.Enabled then
        return
    end

    -- Нажатия с прошлого опроса копит транспорт (`NetPeerPressed`): мгновенное
    -- чтение их теряло - замерено 28.09, у второй `input from peer:
    -- buttons=00000004` пять раз за 20 с и ни одной строки `partner swings`.
    -- Забираем копилку и тогда, когда зеркала нет, чтобы старое нажатие не
    -- сыграло потом.
    local fresh = 0

    local id = Buddy.Id
    if id == nil or not IsPlaced(id) then
        Buddy.shots = nil
        return
    end

    -- Выстрелы напарника приходят его выстрелами с точкой прицела
    -- (`Buddy.InstallShotRelay`), а не нажатиями: кнопка не говорит, куда он
    -- целился.
    if Buddy.AIM_RELAY then
        local shots = Buddy.shots
        if shots ~= nil and #shots > 0 then
            -- Native weapons consume requests during their frame update.
            -- Preserve packets containing several shots instead of replacing
            -- the same weapon's pending request before it can fire.
            local shot = shots[1]
            if not Buddy.ActionReady(shot) then
                if (_worldTime or 0)-(shot.at or _worldTime or 0)>=2 then
                    table.remove(shots,1)
                    if shot.serial then Buddy.IncomingActions().seen[shot.serial]=nil end
                    NetLog("aim: expired action waiting for body/properties "..tostring(shot.weapon))
                end
                return
            end
pcall(Buddy.WatchShot,id,shot)
            local ok, result = pcall(Buddy.Shoot, id, shot)
            if ok and result~=false then
                table.remove(shots,1)
                if #shots==0 then Buddy.shots=nil end
            else
                if shot.weapon == "SpearWeaponThrowReturn" and (_worldTime or 0) - (shot.at or _worldTime or 0) >= 2 then
                  table.remove(shots, 1)
                  NetLog("aim: expired spear return " .. tostring(shot.serial))
                else
                  Buddy.RetryAction(shot)
                  if not shot.failedLogged then
                    shot.failedLogged = true
                    NetLog("aim: failed " .. tostring(shot.weapon) .. " " .. tostring(result))
                  end
                end
            end
        end
        return
    end

    local buttons = 0
    local was = Buddy.LastButtons or 0
    Buddy.LastButtons = buttons

    local function bitIn(mask, bit)
        return math.floor(mask / bit) % 2 == 1
    end
    local function held(bit)
        return bitIn(buttons, bit) or bitIn(fresh, bit)
    end
    local function pressed(bit)
        return bitIn(fresh, bit) or (bitIn(buttons, bit) and not bitIn(was, bit))
    end

    local weapon = Buddy.PartnerWeapon or Buddy.Weapon or "SwordWeapon"

    if pressed(Buddy.CAST_BIT) then
        Buddy.Swing(id, "RangedWeapon", Buddy.CAST_REACH, true)
    end

    if pressed(Buddy.SPECIAL_BIT) and WeaponData ~= nil and WeaponData[weapon] ~= nil
        and WeaponData[weapon].SecondaryWeapon ~= nil then
        Buddy.Swing(id, WeaponData[weapon].SecondaryWeapon, Buddy.REACH * 3, false)
    end

    if not held(Buddy.ATTACK_BIT) then
        return
    end

    local now = _worldTime or 0
    if now - Buddy.LastHit < Buddy.HIT_GAP then
        return
    end
    Buddy.LastHit = now

    Buddy.Swing(id, weapon, Buddy.REACH, false)
end

-- Линию прицела оружию зеркала гасим до выстрела.
--
-- Движок рисует её от ИГРОКА, которого у зеркала нет, и роняет игру. Замерено
-- 28.09: через 0.2 с после броска зеркала хозяина у второй `FATAL EXCEPTION ...
-- reading address 0x4` в `sgg::Weapon::ShowAimLine+0xc1` (weapon.cpp:1433:
-- юнит владельца, его поле +0x380 пустое). Проверено на хозяине тем же
-- зеркалом: бросок с линией - то же падение, лук с погашенной линией - три
-- выстрела, игра жива. Линию рисуют восемь оружий с `ShowFreeAimLine = true`
-- (PlayerWeapons.sjson): бросок, лук, рывок и броски щита, бросок копья,
-- граната ружья и оба призыва Артемиды. Свойство игра сама меняет оружию
-- героя (`TraitData.lua:16178`) - тем же `SetWeaponProperty` гасим его
-- зеркалу. Ставится оно только на надетое оружие, поэтому сначала
-- `EquipWeapon`, как у героя.
function Buddy.NoAimLine(id, weapon)
    if id == nil or weapon == nil then
        return
    end

    -- Своему герою линия нужна и не роняет: у него игрок есть.
    local mine = CurrentRun ~= nil and CurrentRun.Hero or nil
    if mine ~= nil and mine.ObjectId == id then
        return
    end

    -- Надевать заново в каждой комнате: зеркало после смены карты создаётся
    -- с тем же id и голым. Замерено 28.09: память «уже надето» по одному id
    -- пропустила надевание в новой комнате, свойство легло мимо, и первый же
    -- бросок уронил вторую (05:50:59, тот же `...4131`).
    --
    -- И память «надето в этой комнате» тоже врала: зеркало пересоздаётся и в
    -- той же комнате под тем же id (`buddy: OUR body 1000001` дважды за
    -- переход), свойство ложилось на ненадетое оружие, выстрел с `AutoEquip`
    -- надевал свежее с линией - 18:36:57 хозяин снова упал в `ShowAimLine+0xc1`
    -- после броска зеркала. Флаг, который читает движок, - `ShowFreeAimLine`
    -- (`+0x386` данных оружия: разбор ссылки на строку свойства,
    -- `EngineWin64s.dll+0xf00d0`). Надето ли - спрашиваем у самого оружия: у
    -- ненадетого значения нет.
    local okShown, shown = pcall(GetWeaponDataValue, { Id = id, WeaponName = weapon, Property = "ShowFreeAimLine" })
    if not okShown or shown == nil then
        pcall(EquipWeapon, { Name = weapon, DestinationId = id })
    end

    pcall(SetWeaponProperty, { WeaponName = weapon, DestinationId = id, Property = "ShowFreeAimLine",
        Value = false, ValueChangeType = "Absolute" })
    -- И вторая половина линии прицела: у броска (`RangedWeapon`) и лука есть
    -- `AimLineAnimation` (`Weapons/PlayerWeapons.sjson`: `AuraAimLineNoMovement`),
    -- и по ней движок рисовал линию и при `ShowFreeAimLine=false` - хозяин
    -- падал в `sgg::Weapon::ShowAimLine+0xc1` сразу после броска зеркала
    -- (28.09 13:26:42 и 14:50:19). У оружий игры без линии здесь "null" - так
    -- и зеркалу.
    pcall(SetWeaponProperty, { WeaponName = weapon, DestinationId = id, Property = "AimLineAnimation",
        Value = "null", ValueChangeType = "Absolute" })

    local okNow, now = pcall(GetWeaponDataValue, { Id = id, WeaponName = weapon, Property = "ShowFreeAimLine" })
    if not okNow or now ~= false then
        Buddy.aimMiss = (Buddy.aimMiss or 0) + 1
        if Buddy.aimMiss <= 5 then
            NetLog("buddy: aim line of " .. weapon .. " on " .. tostring(id) .. " is still " .. tostring(now))
        end
    end
end

-- Выстрел зеркала - не выстрел нашего героя.
--
-- Игровые обработчики `OnWeaponFired` оружий героя стрелявшего не проверяют и
-- делают всё НАШЕМУ герою: бросок (`Combat.lua:70`) - счётчик камней по чужому
-- `triggerArgs.Ammo`, красный «последний камень», перезарядка броска при
-- `ReloadAmmoMetaUpgrade`; волна Посейдона - выключенный `Use` и фаза (42);
-- парирование меча, ружьё, щит - свои дары и счётчики. Замерено 29.09 16:44:
-- бросок второй на зеркале `1000001` → у хозяина `UpdateAmmoUI arg=0
-- owner=1000001`.
--
-- Бросок стреляет не в вызове, а после заряда: замерено 16:54 и 17:02 -
-- вызов `FireWeaponFromUnit` в .697, `OnWeaponCharging` зеркала в .902,
-- выстрел в 26.114, и в нём сначала игровой обработчик, потом наш (движок
-- зовёт обработчики в порядке их записи, наш записан последним). Значит, чей
-- выстрел сейчас обрабатывает игра, видно по очереди зарядов этого оружия:
-- заряд кладёт владельца в очередь, наш обработчик выстрела его снимает, отмена
-- заряда - тоже. Для функций без владельца в аргументах (перезарядка, «последний
-- камень») это единственный признак; `UpdateAmmoUI` владельца несёт сам.
-- Выстрелы, идущие прямо в вызове, покрывает флаг `Buddy.mirrorFire`.
Buddy.HERO_SIDE = {
    UpdateAmmoUI = "RangedWeapon", RangedLastAmmoPresentation = "RangedWeapon",
    ReloadRangedAmmo = "RangedWeapon", StartAmmoReloadPresentation = "RangedWeapon",
    UpdateGunUI = false, AddLimitedWeaponBonus = false, ToggleControl = false, SetPlayerPhasing = false,
}
Buddy.charges = {}

function Buddy.MirrorShooting(weapon)
    if Buddy.mirrorFire then
        return true
    end
    local queue = weapon and Buddy.charges[weapon] or nil
    return queue ~= nil and queue[1] ~= nil and Buddy.Id ~= nil and queue[1] == Buddy.Id
end

function Buddy.DropCharge(weapon, owner)
    local queue = Buddy.charges[weapon]
    if queue == nil then
        return
    end
    for i, id in ipairs(queue) do
        if id == owner then
            table.remove(queue, i)
            return
        end
    end
end

function Buddy.ForeignHeroEvent()
    if Buddy.Id == nil then return false end
    if Buddy.mirrorFire then return true end
    for level = 3, 8 do
        if debug.getinfo(level, "f") == nil then break end
        for index = 1, 4 do
            local name, value = debug.getlocal(level, index)
            if name == nil then break end
            if type(value) == "table" then
                if value.CoopNetEcho and value.Id==Buddy.Id then return true end
                local victim=value.TriggeredByTable
                local effect=value.EffectName
                local mark=victim and effect and tostring(victim.ObjectId).."/"..effect
                if mark and Buddy.remoteEffectEcho and (Buddy.remoteEffectEcho[mark] or -1)>=(_worldTime or 0) then return true end
                local owner = value.OwnerTable or value.AttackerTable or (value.name and value.TriggeredByTable)
                local id = type(owner) == "table" and owner.ObjectId or value.AttackerId
                if id ~= nil then return id == Buddy.Id end
            end
        end
    end
    return false
end

-- Vanilla DashManeuver reads the local hero directly, including RallyHealth.
-- A replayed partner dash must never spend or heal that local resource.
function Buddy.InstallDashOwnership()
    if Buddy.dashOwnership or type(DashManeuver)~="function" then return end
    Buddy.dashOwnership=true
    local real=DashManeuver
    DashManeuver=function(...)
        if Buddy.mirrorFire or Buddy.ForeignHeroEvent() then return end
        return real(...)
    end
end

function Buddy.InstallTraitOwnership()
    if Buddy.traitOwnership or GetHeroTraitValues == nil then return end
    Buddy.traitOwnership = true
    local values, total, has = GetHeroTraitValues, GetTotalHeroTraitValue, HeroHasTrait
    GetHeroTraitValues = function(property, args)
        if (args == nil or args.Unit == nil) and Buddy.ForeignHeroEvent() then return {} end
        return values(property, args)
    end
    GetTotalHeroTraitValue = function(property, args)
        if (args == nil or args.Hero == nil) and Buddy.ForeignHeroEvent() then
            return args and args.IsMultiplier and 1 or 0
        end
        local value = total(property, args)
        -- Native multipliers combine as 1 + sum(each - 1). Only global enemy
        -- spawn difficulty comes from the partner; personal Chaos curses stay local.
        if property == "SpawnMultiplier" and args and args.IsMultiplier then
            value = value + (Buddy.PartnerSpawnMultiplier or 1) - 1
        end
        return value
    end
    HeroHasTrait = function(name)
        if Buddy.ForeignHeroEvent() then return false end
        return has(name)
    end
    local transform = SetTransformingTraitsOnLoot
    if transform then
        SetTransformingTraitsOnLoot = function(lootData, choiceData)
            if Role() == "client" and lootData and lootData.Name == "TrialUpgrade" then
                -- UpgradeChoice synchronizes RNG immediately before generation;
                -- an earlier room-entry offset is erased by that synchronization.
                for i=1,7 do RandomInt(1,1000) end
            end
            return transform(lootData, choiceData)
        end
    end
end

-- Capture the native fired owner while Combat.lua still has triggerArgs.
-- Its delayed reload coroutine starts after our fired callback drops charges.
function Buddy.WeaponEventOwner(weapon)
    for level=3,8 do
        if debug.getinfo(level,"f")==nil then break end
        for index=1,8 do
            local name,value=debug.getlocal(level,index)
            if name==nil then break end
            if type(value)=="table" and value.name==weapon and type(value.OwnerTable)=="table"
                and type(value.OwnerTable.ObjectId)=="number" then return value.OwnerTable.ObjectId end
        end
    end
end

function Buddy.InstallReloadThreadGuard()
    if Buddy.reloadThreadGuard or type(thread)~="function" then return end
    Buddy.reloadThreadGuard=true
    local realThread=thread
    local owners=setmetatable({},{__mode="k"})
    Buddy.reloadThreadOwners=owners
    thread=function(fn,...)
        if type(ReloadRangedAmmo)~="function" or fn~=ReloadRangedAmmo then return realThread(fn,...) end
        local owner=Buddy.WeaponEventOwner("RangedWeapon")
        if (owner~=nil and owner==Buddy.Id) or (owner==nil and Buddy.MirrorShooting("RangedWeapon")) then
            NetLog("buddy: delayed partner cast reload skipped at scheduling")
            return
        end
        if owner==nil then return realThread(fn,...) end
        local function run(...)
            local co=coroutine.running()
            local previous=owners[co]
            owners[co]=owner
            local function finish(ok,...)
                owners[co]=previous
                if not ok then error((...),0) end
                return ...
            end
            return finish(pcall(fn,...))
        end
        return realThread(run,...)
    end
end

function Buddy.InstallMirrorFireGuard()
    if Buddy.fireGuarded or OnWeaponCharging == nil or OnWeaponFired == nil then
        return
    end
    Buddy.fireGuarded = true

    for name, weapon in pairs(Buddy.HERO_SIDE) do
        local real = _G[name]
        if type(real) == "function" then
            _ENV[name] = function(...)
                local a = ...
                local scoped=name=="ReloadRangedAmmo" and Buddy.reloadThreadOwners and Buddy.reloadThreadOwners[coroutine.running()]
                local mirrorShot
                -- Кто стрелял, несёт сам аргумент обработчика (`triggerArgs`
                -- броска и ружья): тогда решаем по нему, без очереди.
                if scoped~=nil and scoped~=false then
                    mirrorShot=scoped==Buddy.Id
                elseif type(a) == "table" and a.OwnerTable ~= nil then
                    mirrorShot = Buddy.Id ~= nil and a.OwnerTable.ObjectId == Buddy.Id
                else
                    mirrorShot = Buddy.MirrorShooting(weapon or nil)
                end
                if mirrorShot then
                    Buddy.mirrorSkipped = (Buddy.mirrorSkipped or 0) + 1
                    if Buddy.mirrorSkipped <= 5 or Buddy.mirrorSkipped % 50 == 0 then
                        NetLog("buddy: " .. name .. " belongs to our hero - skipped for the mirror's shot (" ..
                            Buddy.mirrorSkipped .. ")")
                    end
                    return
                end
                return real(...)
            end
        end
    end

    local function owner(t)
        return t ~= nil and t.OwnerTable ~= nil and t.OwnerTable.ObjectId or nil
    end
    OnWeaponCharging({ function(t)
        local id = owner(t)
        Buddy.ApplyReplayCharge(id, t and t.name)
        Buddy.ApplyReplayFrame(id,t and t.name)
        if id ~= nil and t.name ~= nil then
            Buddy.charges[t.name] = Buddy.charges[t.name] or {}
            table.insert(Buddy.charges[t.name], id)
        end
    end })
    if OnWeaponChargeCanceled ~= nil then
        OnWeaponChargeCanceled({ function(t)
            if t ~= nil and t.name ~= nil then
                Buddy.DropCharge(t.name, owner(t))
                if Buddy.replayFrames and Buddy.replayFrames[t.name] and Buddy.replayFrames[t.name].id==owner(t) then Buddy.replayFrames[t.name]=nil end
            end
        end })
    end
    OnWeaponFired({ function(t)
        if t ~= nil and t.name ~= nil then
            local id = owner(t)
            Buddy.DropCharge(t.name, id)
            if Buddy.replayFrames and Buddy.replayFrames[t.name] and Buddy.replayFrames[t.name].id==id then Buddy.replayFrames[t.name]=nil end
            if id ~= nil and id == Buddy.Id then
                Buddy.nativeFired = Buddy.nativeFired or {}
                Buddy.nativeFired[t.name] = (Buddy.nativeFired[t.name] or 0) + 1
                Buddy.OnReplayDashFired(id,t.name)
                Buddy.NativeActionFired(t.name,t.Volley)
            end
        end
    end })

    Buddy.InstallReloadThreadGuard()
    NetLog("buddy: our hero's weapon handlers stay quiet for the mirror's shots")
end

function Buddy.PrepareNativeReplay(id,weapon)
    Buddy.NoAimLine(id,weapon)
    -- Base hit stuns share the same owner-authoritative E3 path as boon
    -- statuses. Only enable it with the exact native application context.
    if NetEffectOriginReady and NetEffectOriginReady() then
        for _,effect in ipairs({"OnHitStun","OnHitStunPerfectCharge"}) do
            local ok,active=pcall(GetEffectDataValue,{Id=id,WeaponName=weapon,EffectName=effect,Property="Active"})
            if ok and type(active)=="boolean" then
                SetEffectProperty({DestinationId=id,WeaponName=weapon,EffectName=effect,Property="Active",Value=false,ValueChangeType="Absolute",CoopNetEcho=true})
            end
        end
    end
for property, value in pairs({ Enabled = true, MinChargeToFire = 0, ChargeTime = 0, ChargeTimeFrames = 0, FireOnRelease = false, IgnoreOwnerAttackDisabled = true, SwapOnFire = "null", FullyAutomatic = true, ForceReleaseOnFire = false, LockTrigger = false, LockTriggerForCharge = false, LockTriggerForClip = false, AcceptTriggerLockRequests = false, LockTriggerTransferFromOnSwap = false }) do
        SetWeaponProperty({ WeaponName = weapon, DestinationId = id, Property = property,
            Value = value, ValueChangeType = "Absolute", CoopNetEcho = true })
    end
end

-- Charge starts by resetting its native remaining time. Restore the owner's
-- value in that event, before Fire computes its velocity/range/damage. The
-- controllerless copy replays a completed shot and must not charge it anew.
function Buddy.ApplyReplayCharge(id, weapon)
    local pending = Buddy.replayCharges and Buddy.replayCharges[weapon]
    if pending == nil or pending.id ~= id then return end
    Buddy.replayCharges[weapon] = nil
    local restored
    if pending.powerShot and NetSetReplayBowPowerShot then
        restored = NetSetReplayBowPowerShot(id)
    elseif NetSetReplayCharge then
        restored = NetSetReplayCharge(id, weapon, pending.remaining)
    end
    if not restored then
        NetLog("weapons: native replay charge was not restored for " .. tostring(weapon))
    end
end

function Buddy.ApplyReplayFrame(id,weapon)
    local pending=Buddy.replayFrames and Buddy.replayFrames[weapon]
    if not pending or pending.id~=id then return end
    local f=pending.frame
    if not NetSetReplayFireFrame(id,weapon,f.fx,f.fy,f.tx,f.ty,f.angle) then
        NetLog("weapons: native fire frame unavailable for "..tostring(weapon))
    end
end

function Buddy.OwnerMoveFraction(id)
    if NetUnitSpeedFraction == nil then return nil end
    if not CanMove({ Id = id }) then return 0 end
    return NetUnitSpeedFraction(id)
end

function Buddy.FireFromMirror(args)
    Buddy.PrepareNativeReplay(args.Id,args.Weapon)
    if Buddy.replayCharges then Buddy.replayCharges[args.Weapon] = nil end
    if NetSetReplayCharge ~= nil and type(args.CoopChargeTime) == "number" and args.CoopChargeTime > 0 then
        SetWeaponProperty({ WeaponName = args.Weapon, DestinationId = args.Id,
            Property = "ChargeTime", Value = args.CoopChargeTime,
            ValueChangeType = "Absolute", CoopNetEcho = true })
        Buddy.replayCharges = Buddy.replayCharges or {}
        Buddy.replayCharges[args.Weapon] = { id = args.Id,
            remaining = math.max(0, math.min(args.CoopChargeTime, args.CoopChargeRemaining or 0)),
            powerShot = args.CoopBowPowerShot }
    end
    if Buddy.replayFrames then Buddy.replayFrames[args.Weapon]=nil end
    local frame=args.CoopFireFrame
    args.CoopFireFrame=nil
    if frame and NetSetReplayFireFrame then
        Buddy.replayFrames=Buddy.replayFrames or {}
        Buddy.replayFrames[args.Weapon]={id=args.Id,frame=frame}
    end
    args.CoopChargeTime, args.CoopChargeRemaining, args.CoopBowPowerShot = nil, nil, nil
    -- The owner has already completed charge/reload/cooldown. The replay is
    -- that actual shot, not another local attempt that must wait again.
    args.ReloadInstantly=true
    if NetPrepareWeaponReplay ~= nil then NetPrepareWeaponReplay(args.Id) end
    Buddy.mirrorFire = true
    -- The copy cannot collect the owner's ammunition. Refill finite weapons
    -- through the game's pickup method before replaying their received shot.
    local gotAmmo, ammo = pcall(GetWeaponProperty, { Id = args.Id, WeaponName = args.Weapon, Property = "Ammo" })
    local gotMax, maxAmmo = pcall(GetWeaponMaxAmmo, { Id = args.Id, WeaponName = args.Weapon })
    if gotAmmo and gotMax and type(ammo) == "number" and type(maxAmmo) == "number" and maxAmmo > ammo then
        pcall(RunWeaponMethod, { Id = args.Id, Weapon = args.Weapon, Method = "AddAmmo", Parameters = { maxAmmo-ammo } })
    end
    local ok, err = pcall(Buddy.realFire or FireWeaponFromUnit, args)
    Buddy.mirrorFire = false
    if ok and err~=false and frame and NetSetReplayFireFrame then Buddy.ApplyReplayFrame(args.Id,args.Weapon) end
    return ok and err~=false, err
end

function Buddy.Swing(id, weapon, reach, cast)
    -- Цель — ближайший живой враг, как её выбирает и штатный ИИ.
    local at = GetLocation({ Id = id })
    if at == nil or type(at.X) ~= "number" then
        return
    end

    local target = nil
    local best = nil

    for eid, enemy in pairs(ActiveEnemies or {}) do
        -- Вазы и ловушки в `ActiveEnemies` лежат наравне с врагами, и ближайшей
        -- почти всегда оказывается ваза: замерено, `buddy: attack -> enemy
        -- 410049 Breakable, hp 0`. Бьём только живое с запасом здоровья.
        local name = enemy ~= nil and tostring(enemy.Name) or ""

        if enemy ~= nil and not enemy.IsDead and enemy.Health ~= nil and enemy.Health > 10
            and name ~= "Breakable" and not string.find(name, "Trap") and IsPlaced(eid) then
            local p = GetLocation({ Id = eid })
            if p ~= nil and type(p.X) == "number" then
                local dx = p.X - at.X
                local dy = p.Y - at.Y
                local d = dx * dx + dy * dy
                if best == nil or d < best then
                    best = d
                    target = eid
                end
            end
        end
    end

    -- Враг в досягаемости - взмах в его сторону, как целится и сам человек;
    -- нет - взмах туда, куда тело смотрит. Взмах виден ВСЕГДА: человек нажал
    -- удар, и на чужом экране его напарник бьёт, даже если по воздуху.
    if best == nil or best > reach * reach then
        target = nil
    end

    Buddy.NoAimLine(id, weapon)

    -- Камень у зеркала всегда есть: подобрать свой оно не может (камни его
    -- броска здесь не падают), а без заряда оружие броска не выстрелит.
    if cast then
        pcall(SetWeaponProperty, { WeaponName = weapon, DestinationId = id, Property = "Ammo", Value = 1,
            ValueChangeType = "Absolute" })
    end

    -- Взмах - ЕГО оружием и так, как это делает сама игра для ИИ
    -- (`EnemyAI.lua:2396-2408`): клип тела, дуга поверх, затем оружие.
    --
    -- Урона здесь нет. Урон напарника считает ЕГО копия, со всеми его дарами,
    -- молотом и оружием, и присылает числом (`X`, `OnDamageMessage`) - замерено
    -- `damage: partner hit ... for 20`. Прежние 30 от имени зеркала ложились
    -- сверху, и каждый его удар у хозяина бил дважды.
    local swing = GetBaseDataValue({ Type = "Weapon", Name = weapon, Property = "FireGraphic" })
    local arc = GetBaseDataValue({ Type = "Weapon", Name = weapon, Property = "FireFx" })

    if target ~= nil then
        pcall(AngleTowardTarget, { Id = id, DestinationId = target })
    end

    if type(swing) == "string" and swing ~= "null" then
        pcall(SetAnimation, { Name = swing, DestinationId = id })
    end

    if type(arc) == "string" and arc ~= "null" then
        pcall(CreateAnimation, { Name = arc, DestinationId = id })
    end

    local ok = Buddy.FireFromMirror({ Weapon = weapon, Id = id, DestinationId = target or id, AutoEquip = true })

    local victim = target ~= nil and ActiveEnemies[target] or nil
    NetLog(string.format("buddy: the partner swings %s (%s/%s) -> %s %s, ok=%s", weapon, tostring(swing),
        tostring(arc), tostring(target), tostring(victim and victim.Name), tostring(ok)))
end

-- Камень броска зеркала не падает подбираемым.
--
-- Бросок зеркала - показ; настоящий камень напарника лежит на ЕГО копии, и
-- подбирает его он. Игра роняет камень через `CheckAmmoDrop`
-- (`RoomManager.lua:3017`, из `OnProjectileDeath` `Combat.lua:2896` и из
-- застрявшего во враге `DropStoredAmmo`), а чей он - пишет в
-- `storedAmmo.AttackerId` (`Combat.lua:2848`). Камни зеркала не создаём - иначе
-- свой герой подобрал бы лишний бросок.
function Buddy.InstallCastGuard()
    if Buddy.castGuard or CheckAmmoDrop == nil then
        return
    end
    Buddy.castGuard = true

    local real = CheckAmmoDrop
    CheckAmmoDrop = function(currentRun, targetId, ammoDropData, numDrops)
        if ammoDropData ~= nil and Buddy.Id ~= nil and ammoDropData.AttackerId == Buddy.Id then
            NetLog("buddy: the partner's cast stone is not dropped here, it is on the partner's copy")
            return
        end
        return real(currentRun, targetId, ammoDropData, numDrops)
    end

    NetLog("buddy: cast stone guard installed")
end

local function ReportHeroes()
    if CurrentRun == nil then
        return
    end

    local second = rawget(CurrentRun, "Hero2")
    WatchSecondPlayer(second)

    -- Здесь намеренно прямое поле: MyHero объявлена ниже по файлу, а строка
    -- нужна только для лога.
    NetLog("heroes: p1 " .. Describe(CurrentRun.Hero) .. " | p2 " .. Describe(second))
end

-- ------------------------------------------------------------------ zoom

-- The local co-op mod used to shrink the camera so two heroes fit one screen,
-- multiplying the room's zoom every time a room was built. That number lives in
-- the run and goes into the save, so a run touched by it stays zoomed out for
-- good - which is why the view kept ending up grey no matter what the code did.
-- Every room is put back to the zoom its own data asks for.
local zoomFixed = nil

local function RestoreZoom()
    if CurrentRun == nil or CurrentRun.CurrentRoom == nil then
        return
    end

    local room = CurrentRun.CurrentRoom
    local template = RoomData ~= nil and RoomData[room.Name] or nil
    if template == nil then
        return
    end

    if room.ZoomFraction == template.ZoomFraction then
        return
    end

    if zoomFixed ~= room.Name then
        zoomFixed = room.Name
        NetLog("zoom: " .. room.Name .. " was " .. tostring(room.ZoomFraction) .. ", restoring " ..
            tostring(template.ZoomFraction))
    end

    room.ZoomFraction = template.ZoomFraction

    -- The room value is only read when the map loads, so the live camera is
    -- pushed back to normal as well.
    AdjustZoom({ Fraction = template.ZoomFraction or 1.0, Duration = 0.2 })
end

-- --------------------------------------------------------- hero streaming

local function CurrentRoomName()
    if CurrentRun == nil then
        return nil
    end

    -- В ДОМЕ АИДА КОМНАТА - ДОМ, А НЕ ПОСЛЕДНЯЯ КОМНАТА УМЕРШЕГО ЗАБЕГА.
    --
    -- Заказчик: «на втором экране нет персонажа, нету камеры». Замерено 27.09:
    -- хозяин загрузился в Дом (`dead=true`, карта `DeathArea`), а
    -- `CurrentRun.CurrentRoom.Name` у него осталось `A_Combat09`. Этой меткой
    -- помечаются положения тел, и вторая копия, стоявшая в настоящей
    -- `A_Combat09`, принимала их как свои: её тело `2001,5234` - ровно зеркало
    -- второй в Доме у хозяина (`2002,5234`), а тело хозяина у неё - его точка
    -- в Доме (`2278,5047`). Координаты Дома в чужой карте - это пустота за
    -- краем комнаты: героя не видно, камера смотрит в темноту.
    -- Игра сама различает эти места: в Доме задан `CurrentDeathAreaRoom`
    -- (`DeathLoop.lua`), при начале забега `StartOver` его снимает.
    if CurrentDeathAreaRoom ~= nil and CurrentDeathAreaRoom.Name ~= nil then
        return CurrentDeathAreaRoom.Name
    end

    if CurrentRun.CurrentRoom == nil then
        return nil
    end

    return CurrentRun.CurrentRoom.Name
end

-- Тело партнёра здесь никто не водит.
--
-- Его ведёт его же ввод, пришедший по сети и отданный движку падом. Сеть нужна
-- только чтобы знать, где он на самом деле оказался, и гасить разницу, не дёргая
-- тело. Всё, что раньше стояло на этом месте - ведение телом вручную - снято, и
-- вот итог тех замеров, чтобы никто не начал заново:
--
--   * Move({ Angle, Speed }) двигает, но локомоцию не запускает: тело скользит
--     в позе покоя. Во всей игре этот вызов применяется только к интерфейсу и
--     эффектам, никогда к живым.
--   * Move({ DestinationId }) целится туда, где цель стояла в момент приказа, и
--     доехавшее тело глохнет до Stop. Маркер уехал на 2466, тело осталось на 2040.
--   * Ведение скоростью колебалось: 37-50 px средней ошибки против 10-19 у
--     простой коррекции, пики 1146 px/s там, где хост не проходил 549.
--   * Прицел на 260 px вперёд загонял тело за порог аварийного телепорта - 6708 px/s.

-- Последняя точка партнёра, чтобы читать по потоку его скорость и направление.
-- Нужны для упреждения (пакет к моменту применения уже устарел на задержку сети)
-- и чтобы не крутить угол бегущему телу.
local incoming = {}

local function PartnerSpeed(id)
    local last = incoming[id]
    return last ~= nil and last.speed or 0
end

local function PartnerMotion(id, x, y, now)
    local last = incoming[id]

    -- Two points in the same frame give no time to divide by; the last honest
    -- reading is a better answer than pretending the hero stopped.
    local speed = last ~= nil and last.speed or 0
    local dirX = last ~= nil and last.dirX or 0
    local dirY = last ~= nil and last.dirY or 0

    if last ~= nil then
        local dt = now - last.at
        local dx = x - last.x
        local dy = y - last.y
        local step = math.sqrt(dx * dx + dy * dy)

        if dt > 0.005 and dt <= 0.5 then
            -- Сглажено: точки целые, на шаге в 33 мс их округление - ±30 px/s.
            speed = last.speed * 0.6 + (step / dt) * 0.4
            -- Встал на месте: скорость обнуляется сразу, а не затухает за
            -- полсекунды - иначе зеркало ещё столько же бежит в пустоту и
            -- потом возвращается телепортом (дрожь на остановке).
            if step <= 1.0 then
                speed = 0
            end
            if step > 0.5 then
                dirX = dx / step
                dirY = dy / step
            end
        end
    end

    incoming[id] = { x = x, y = y, at = now, speed = speed, dirX = dirX, dirY = dirY }
    return speed, dirX, dirY
end

-- Локомоцию движок ведёт сам: бег, старт, остановка и покой выбираются им по
-- скорости тела (HighSpeedAnimation/LowSpeedAnimation в PlayerUnits.sjson).
-- Навязывание этих клипов по сети ломало именно их: цикл перезапускался с
-- первого кадра и читался как рванина. Всё прочее - замахи, рывки, реакции -
-- движку из ввода не всегда очевидно, и это передаётся.
local function IsLocomotion(name)
    return string.match(name, "^ZagreusRun") ~= nil
        or string.match(name, "^ZagreusIdle") ~= nil
        or string.match(name, "^ZagreusStart") ~= nil
        or string.match(name, "^ZagreusStop") ~= nil
        or string.match(name, "^ZagreusWalk") ~= nil
end

-- Where the body looks, taken from the host rather than worked out here.
--
-- This only gets to speak when the body is standing. A walking body is turned
-- by the walk itself, toward wherever it is going, and forcing an angle on top
-- of that fought the walk - the two disagreed by up to 170 degrees in a
-- measurement. Standing still, nothing else is turning the body, so the host's
-- own angle is what it should show: that is where a swing, a cast or just
-- looking around lives.
local facing = {}

local function FaceTo(id, angle)
    if id == nil or angle == nil then
        return
    end

    local now = _worldTime or 0
    local last = facing[id]

    if last ~= nil then
        local turn = math.abs(((angle - last.angle + 180) % 360) - 180)
        if turn < 4 and now - last.at < 0.1 then
            return
        end
    end

    -- SetAngle does not stick: the engine holds a goal angle for a hero and
    -- pulls the body back to it within a frame. Measured - SetAngle put the body
    -- at 90 and 0.05 s later it was back at its old 274, while SetGoalAngle held.
    SetGoalAngle({ Id = id, Angle = angle, CompleteAngle = true })
    facing[id] = { angle = angle, at = now }
end


-- The outline marks the OTHER player, never yourself: on every screen that is
-- the partner's mirror, `CurrentRun.Hero2`.
--
-- Bodies are rebuilt on every room change and can come back under the same id,
-- so the outline is tied to the body table, not to the id.
--
-- Обводка ставится раз на тело и снимается до того, как тело уйдёт.
-- Раньше `AddOutline` звался на каждый пакет положения (десятки раз в
-- секунду), а снятия не было вовсе: зеркало уходило `Destroy` и сменой карты
-- обведённым. Игра обводку своих юнитов снимает сама перед смертью
-- (`RemoveOutline`, `Combat.lua:1113`). Падение 38 - освобождённая таблица
-- параметров полноэкранного прохода (`HashGuid -> float`,
-- `DrawFullscreenQuad`) на загрузке карты; 29.09 23:51:19 у второй то же на
-- загрузке Дома после смерти, где нет ни сцены дара, ни ухода дверью -
-- обведённое зелёным зеркало было живо до самой загрузки.
local outlined = { id = nil, body = nil, gone = nil, logged = {} }

local function MarkOther(id)
    if id == nil or not IsPlaced(id) then
        return
    end

    local body = CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil
    local now = _worldTime or 0
    -- Раз в 1,5 с повторно: 02.10 после «сбежать» зелёная обводка не
    -- появлялась, пока не начинался бой - движок сбрасывает её на показах
    -- забега, а раз на тело её никто не возвращал (до 30.09 ставилась на
    -- каждый пакет). Реже пакетов, чтобы не молотить `AddOutline`.
    if outlined.id == id and outlined.body == body and now - (outlined.at or -9) < 1.5 and now >= (outlined.at or 0) then
        return
    end
    -- Снятую перед уходом обводку то же тело назад не получает: пакеты
    -- положения идут и в кадры загрузки карты.
    if body ~= nil and body == outlined.gone then
        return
    end

    AddOutline({ Id = id, R = 80, G = 190, B = 255, Opacity = 0.6, Thickness = 1, Threshold = 0.6 })
    outlined.id = id
    outlined.body = body
    outlined.at = now

    if not outlined.logged[id] then
        outlined.logged[id] = true
        NetLog("outline: marking the other player, id " .. tostring(id))
    end
end

function outlined.Remove(why)
    local id = outlined.id
    outlined.gone = outlined.body or (CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil)
    outlined.id = nil
    outlined.body = nil
    if id ~= nil and IsPlaced(id) and RemoveOutline ~= nil then
        pcall(RemoveOutline, { Id = id })
        NetLog("outline: removed from " .. tostring(id) .. " (" .. tostring(why) .. ")")
    end
end

-- Both sides refresh it on their own clock, so it survives a rebuilt body even
-- when no position packet has arrived yet.
function outlined.Refresh()
    if CurrentRun == nil then
        return
    end
    local second = rawget(CurrentRun, "Hero2")
    MarkOther(second ~= nil and second.ObjectId or nil)
end

-- Which body belongs to which player, by object id. Asking CurrentRun.Hero at
-- the moment of an event does not answer that: the mod hands out the hero of
-- the running coroutine, so player two's own swing arrives claiming to be
-- player one. Object ids do not lie, and they are read here, in the pump, where
-- the coroutine is nobody's in particular.
local slotOf = {}

-- Кто здесь «свой» герой - вопрос, на который CurrentRun.Hero отвечает неверно.
--
-- Кооп-мод виртуализирует это поле: оно отдаёт героя ТЕКУЩЕЙ корутины. Насос
-- крутится в чужих корутинах тоже, и в такой момент «свой герой» оказывается
-- напарником. Тогда копия рассказывает по сети координаты чужого тела как свои,
-- а на той стороне это тело подтягивают к ним - и два персонажа слипаются в
-- одного. Ровно это и увидел заказчик.
--
-- Напарник опознаётся честно: rawget(CurrentRun, "Hero2") - настоящее поле, а
-- не виртуальное. Свой герой - тот, кто не напарник; последнее верное значение
-- запоминается и служит ответом в те моменты, когда виртуализация врёт.
local ownHero = nil
local ownHeroConfusions = 0

local function MyHero()
    if CurrentRun == nil then
        return nil
    end

    local partner = rawget(CurrentRun, "Hero2")
    local hero = CurrentRun.Hero

    if hero ~= nil and hero.ObjectId ~= nil and (partner == nil or hero.ObjectId ~= partner.ObjectId) then
        ownHero = hero
        return hero
    end

    ownHeroConfusions = ownHeroConfusions + 1
    if ownHeroConfusions <= 3 or ownHeroConfusions % 200 == 0 then
        NetLog("heroes: CurrentRun.Hero pointed at the partner, using the remembered one (" ..
            tostring(ownHeroConfusions) .. ")")
    end

    return ownHero
end

-- Оружие напарника - ЕГО оружие, и каждая копия сообщает своё.
--
-- Раньше зеркалу давалось «первое оружие, которого нет у меня»
-- (`Buddy.WeaponName`): замерено 27.09, у второй `WPN mine=SwordWeapon`, а её
-- зеркало у хозяина `buddy=SpearWeapon` - она рубит мечом, а на экране хозяина
-- тычет копьём. Оружие берётся в Доме у стойки (`PickupWeaponKit` ->
-- `EquipPlayerWeapon`, `Interactables.lua:65`) и живёт в `Hero.Weapons` своей
-- копии, так что правду о нём знает только она. Шлём своё при смене и раз в
-- несколько секунд - пакет может потеряться.
Buddy.WEAPON_EVERY = 3.0

function Buddy.MyWeapon()
    if Buddy.weaponCache then return Buddy.weaponCache end
    local hero = MyHero()
    if hero == nil or hero.Weapons == nil or WeaponSets == nil or WeaponSets.HeroMeleeWeapons == nil then
        return nil
    end

    for _, name in ipairs(WeaponSets.HeroMeleeWeapons) do
        if hero.Weapons[name] then
            Buddy.weaponCache=name
local ok, equippedAspect = pcall(GetEquippedWeaponTraitIndex, name)
if ok and type(equippedAspect) == "number" and equippedAspect == math.floor(equippedAspect) and equippedAspect >= 1 and equippedAspect <= 4 then
  Buddy.mineAspect = equippedAspect
else
  Buddy.mineAspect = 1
end
            return name
        end
    end

    return nil
end

function Buddy.SetFriendlyProjectiles(hero)
    -- Native contact filtering excludes only the OTHER hero from a player's
    -- projectile scan. Owner catch and enemy/trap contacts stay native.
    local mirror=CurrentRun and rawget(CurrentRun,"Hero2")
    if not hero or not hero.ObjectId or not mirror or not mirror.ObjectId or not IsPlaced(mirror.ObjectId) then return false end
    local ready=type(NetHeroProjectileTargetsReady)=="function" and NetHeroProjectileTargetsReady()
        and type(NetHeroProjectilePeers)=="function" and NetHeroProjectilePeers(hero.ObjectId,mirror.ObjectId)==true
    SetLifeProperty({DestinationId=mirror.ObjectId,Property="HomingEligible",Value=ready==true,CoopNetEcho=true})
    SetLifeProperty({DestinationId=mirror.ObjectId,Property="JumpTargetEligible",Value=ready==true,CoopNetEcho=true})
    if ready then SetThingProperty({DestinationId=hero.ObjectId,Property="StopsProjectiles",Value=true,CoopNetEcho=true}) end
    SetThingProperty({DestinationId=mirror.ObjectId,Property="StopsProjectiles",Value=ready==true,CoopNetEcho=true})
    if not ready and not Buddy.contactUnavailable then
        Buddy.contactUnavailable=true
        NetLog("projectiles: matching native contact layer required before partner action replay")
    end
    return ready==true
end

function Buddy.SendWorldTraits(hero)
    local multiplier = 1
    local deaths,seen={},{}
    for _, trait in pairs(hero and hero.Traits or {}) do
        if type(trait.SpawnMultiplier) == "number" then multiplier = multiplier + trait.SpawnMultiplier - 1 end
        for _,spec in pairs(trait.AddEnemyOnDeathWeapons or {}) do
            if type(spec.Weapon)=="string" then
                local record=spec.Weapon.."|"..table.concat(spec.LegalUnits or {},",")
                if not seen[record] then deaths[#deaths+1]=record seen[record]=true end
            end
        end
    end
    table.sort(deaths)
    local scope = tostring(CurrentRoomName())
    local packet = "CT " .. scope .. " " .. math.floor(multiplier*10000+0.5)
    local deathPacket="CW "..scope.." "..(#deaths>0 and table.concat(deaths,";") or "-")
    local now = _worldTime or 0
    if packet ~= Buddy.worldTraitsPacket or deathPacket~=Buddy.worldDeathPacket or now-(Buddy.worldTraitsAt or -99)>=1 then
        Buddy.worldTraitsPacket, Buddy.worldTraitsAt = packet, now
        Buddy.worldDeathPacket=deathPacket
        NetSend(packet)
        NetSend(deathPacket)
    end
end

function Buddy.SendWeapon()
    local mine = Buddy.MyWeapon()
    if mine == nil then
        return
    end

    local now = _worldTime or 0
    local at = Buddy.SentWeaponAt or 0
    if mine == Buddy.SentWeapon and now >= at and now - at < Buddy.WEAPON_EVERY then
        return
    end

    if mine ~= Buddy.SentWeapon then
        NetLog("weapon: mine is " .. mine .. " (was " .. tostring(Buddy.SentWeapon) .. "), telling the partner")
    end

    Buddy.SetFriendlyProjectiles(MyHero())
    Buddy.SentWeapon = mine
    Buddy.SentWeaponAt = now
NetSend("M "..mine.." "..tostring(Buddy.mineAspect))
end

function Buddy.OnWeapon(text)
local name, aspect = string.match(text, "^M (%S+) ([1-4])$")
if not name then
  name = string.match(text, "^M (%S+)$")
end
    if name == nil then
        return false
    end

    if WeaponData == nil or WeaponData[name] == nil then
        NetLog("weapon: the partner sent an unknown weapon " .. name)
        return true
    end

Buddy.partnerAspect = tonumber(aspect) or 1
    if Buddy.PartnerWeapon == name then
        return true
    end

    NetLog("weapon: the partner now holds " .. name .. " (was " .. tostring(Buddy.PartnerWeapon) .. ")")
    Buddy.PartnerWeapon = name
    Buddy.Weapon = name

    -- Таблица зеркала - тот же вид, что у героя: одно оружие ближнего боя и
    -- его пара (`EquipPlayerWeapon`, `Combat.lua:3738-3765`). Телу ничего не
    -- надеваем - взмах идёт с `AutoEquip`, как у отыгрыша ударов.
    local buddy = CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil
    if buddy ~= nil and buddy.Weapons ~= nil then
        for _, other in ipairs(WeaponSets.HeroMeleeWeapons) do
            buddy.Weapons[other] = nil
            if WeaponData[other] ~= nil and WeaponData[other].SecondaryWeapon ~= nil then
                buddy.Weapons[WeaponData[other].SecondaryWeapon] = nil
            end
        end
        buddy.Weapons[name] = true
        if WeaponData[name].SecondaryWeapon ~= nil then
            buddy.Weapons[WeaponData[name].SecondaryWeapon] = true
        end
    end

    return true
end

-- Эффекты даров напарника - на оружии его зеркала.
--
-- Эффект дара на враге (проклятие Ареса `DelayedDamage`, слабость Афродиты
-- `ReduceDamageOutput`, холод Деметры `DemeterSlow`, похмелье Диониса
-- `DamageOverTime`) кладёт не Lua, а сам снаряд: дар включает эффект в
-- свойствах оружия героя (`PropertyChanges` с `EffectName`,
-- `ApplyWeaponPropertyChange`, `UpgradeManager.lua:17`). Зеркало напарника
-- повторяет его выстрелы голым оружием, и эффекты его даров на врагов этой
-- копии не ложились вовсе. Замерено 28.09 снимками SNAP, 157 пар: похмелье
-- хозяина только у хозяина (96), проклятие второй только у второй (22), холод
-- второй только у неё (3), у обеих - ни одного.
--
-- Владелец шлёт уже посчитанные значения своих даров (`hero.Traits` хранит
-- обработанные `PropertyChanges` с `ChangeValue` - без нового броска ГСЧ),
-- сосед кладёт их игровым `ApplyWeaponPropertyChange` на оружие зеркала. Урон
-- зеркала не засчитывается (обёртка `Damage`), поэтому урон проклятий, как и
-- раньше, приходит числом от владельца; здесь - сам эффект и его действие:
-- холод замедляет врага, слабость ослабляет его удары.
Buddy.BOONS_EVERY = 6.0

-- Оружие героя, чьи эффекты уезжают: удар, особый, бросок, рывок и удар в
-- рывке. Замерено 28.09: без рывка слабость Афродиты с рывка оставалась только
-- у владельца. Зеркало рывком не бьёт - эффект от него кладёт пересылка
-- (`Buddy.PumpEffects`).
function Buddy.BoonKit(melee, hero)
    local kit = { RangedWeapon = true, RushWeapon = true }
    if melee ~= nil then
        kit[melee] = true
        local data = WeaponData ~= nil and WeaponData[melee] or nil
        if data ~= nil and data.SecondaryWeapon ~= nil then
            kit[data.SecondaryWeapon] = true
        end
        local prefix = string.gsub(melee, "Weapon$", "")
        for _, dash in ipairs(WeaponSets ~= nil and WeaponSets.HeroDashWeapons or {}) do
            if string.sub(dash, 1, #prefix) == prefix then
                kit[dash] = true
            end
        end
    end
    for name in pairs(hero ~= nil and hero.Weapons or {}) do
        kit[name] = true
    end
    -- Passive/call/cast applicators are equipped outside hero.Weapons.
    for _, trait in pairs(hero ~= nil and hero.Traits or {}) do
        for _, name in pairs(trait.PreEquipWeapons or {}) do kit[name] = true end
        for _, change in pairs(trait.PropertyChanges or {}) do
            for _, name in pairs(change.WeaponNames or { change.WeaponName }) do
                if name ~= nil then kit[name] = true end
            end
        end
    end
    for _, list in pairs({ hero ~= nil and hero.OnDamageWeapons or {},
        hero ~= nil and hero.OnFireWeapons or {} }) do
        for _, powers in pairs(list) do
            if type(powers) == "table" then for name in pairs(powers) do kit[name] = true end end
        end
    end
    for _, list in pairs({ hero ~= nil and hero.OnHitWeapons or {},
        hero ~= nil and hero.OnDamagedWeapons or {} }) do
        for name in pairs(list) do kit[name] = true end
    end
    for _, name in pairs(hero ~= nil and hero.OnSlamWeapons or {}) do kit[name] = true end
    local changed = true
    while changed do
        changed = false
        for name in pairs(kit) do
            -- Swapped throws/returns/combos are part of the native weapon set,
            -- not necessarily LinkedWeaponUpgrades. Hammer changes target them.
            for _, sets in ipairs({ (WeaponSets or {}).LinkedWeaponUpgrades or {},
                (WeaponSets or {}).HeroWeaponSets or {} }) do
                for _, linked in pairs(sets[name] or {}) do
                    if not kit[linked] then kit[linked], changed = true, true end
                end
            end
        end
    end
    return kit
end

-- Вид даров на оружие зеркала переносится: цвет и вспышки (`...Fx`,
-- `...Graphic`, `...Anim` оружия и снаряда) - красные стрелы Ареса и т. п.
--
-- 28.09 его откатывали из-за трёх падений дня; к 29.09 два из них объяснены
-- другим: линия прицела (`ShowAimLine`) - память «оружие надето», 40; порча
-- таблицы на загрузке карты - уход в кадр закрытия экрана дара, 38. Третье
-- (снаряд без атакующего, `Combat.lua:2848`) - снаряд зеркала, долетевший
-- после его снятия, закрыто `ExpireProjectiles` перед снятием (36). Поэтому
-- снова переносится и сам снаряд оружия (`Projectile`): бросок Диониса у
-- зеркала - лоб с лужей, рывок Ареса - клинки, как у владельца.
--
-- И «форма» выстрела: сколько снарядов и как они расходятся. 02.10 живая игра:
-- молот Дедала «тройной выстрел» у зеркала давал одну стрелу вместо трёх -
-- число снарядов (`NumProjectiles`) и разброс оружия зеркалу не переносились.
-- Список закрытый и числовой: незнакомое свойство оружия уже роняло движок
-- (`ShowFreeAimLine`, дефект 24), эти - обычные поля данных оружия.
Buddy.SHAPE = {
    NumProjectiles = true, ProjectileInterval = true, ProjectileSpacing = true,
    ProjectileOffsetStart = true, ProjectileAngleOffset = true,
    ProjectileAngleOffsetMin = true, ProjectileAngleOffsetMax = true,
}

function Buddy.IsLook(prop)
    prop = tostring(prop)
    return prop == "Projectile" or Buddy.SHAPE[prop] == true or string.find(prop, "Fx$") ~= nil
        or string.find(prop, "Graphic$") ~= nil or string.find(prop, "Anim$") ~= nil
end

-- Число - целым в десятитысячных: `tostring` дробного здесь пишет запятую
-- (замерено: `Id` дара ушёл как `181603,517...`), и `tonumber` у соседа его не
-- прочтёт.
function Buddy.BoonValue(v)
    if type(v) == "boolean" then
        return v and "b1" or "b0"
    elseif type(v) == "number" then
        -- Lua's integer formatter rejects scaled ObjectIds beyond its native
        -- integer range. Keep the existing fixed-point wire representation,
        -- but format the rounded number without converting it to a C integer.
        local scaled = v * 10000
        if scaled ~= scaled or scaled == math.huge or scaled == -math.huge then return nil end
        return "m" .. string.format("%.0f", math.floor(scaled + 0.5))
    elseif type(v) == "string" then
        if string.find(v, "[%s|;,%%]") then
            return "x" .. string.gsub(v, ".", function(c) return string.format("%02X", string.byte(c)) end)
        end
        return "s" .. v
    end
    return nil
end

-- Use the same resource fields as StartRoomPreLoadBinks/EquipReferencedWeapons.
-- The peer may own a different aspect, companion or passive applicator.
function Buddy.AssetRecords(hero,melee)
    local assets={}
    local function add(list)
        for _,name in pairs(list or {}) do
            if type(name)=="string" and name~="" then assets[name]=true end
        end
    end
    add(hero and hero.Binks) add(hero and hero.WeaponBinks)
    local kit=Buddy.BoonKit(melee,hero)
    for name in pairs(kit) do
        local data=GetWeaponData and GetWeaponData(hero,name) or (WeaponData and WeaponData[name])
        if data then add(data.Binks) add(data.WeaponBinks) end
    end
    for _,trait in pairs(hero and hero.Traits or {}) do
        add(trait.Binks) add(trait.WeaponBinks) add(trait.LoadBinks)
        for name,data in pairs(trait.WeaponDataOverride or {}) do
            if kit[name] then add(data.Binks) add(data.WeaponBinks) end
        end
    end
    local names={} for name in pairs(assets) do names[#names+1]=name end table.sort(names)
    local records={}
    for _,name in ipairs(names) do records[#records+1]="R|"..Buddy.BoonValue(name) end
    return records
end

function Buddy.LoadBoonAssets(payload)
    if not Buddy.loadedAssets or Buddy.assetRoom~=(CurrentRun and CurrentRun.CurrentRoom) then
        Buddy.assetRoom=CurrentRun and CurrentRun.CurrentRoom Buddy.loadedAssets={} Buddy.loadingAssets={}
    end
    local needed={}
    for record in string.gmatch(payload or "","[^;]+") do
        local encoded=string.match(record,"^R|(.+)$")
        if encoded then
            local name=Buddy.UnpackArgs("Name|"..encoded).Name
            if type(name)=="string" and name~="" and not Buddy.loadedAssets[name] then needed[#needed+1]=name end
        end
    end
    if #needed==0 then return true end
    if not PreLoadBinks then return false end
    -- Load via the native general cache, as EquipReferencedWeapons does for
    -- boons. Never replace/flush the local hero's named WeaponCache.
    local room,loaded,pending=Buddy.assetRoom,Buddy.loadedAssets,Buddy.loadingAssets
    local request={}
    for _,name in ipairs(needed) do
        if not pending[name] then pending[name]=true request[#request+1]=name end
    end
    if #request>0 then
        thread(function()
            wait(0.001)
            if not CurrentRun or CurrentRun.CurrentRoom~=room then return end
            local ok,result=CoopNetProtectedCall("peer-resource-preload",PreLoadBinks,{Names=request})
            for _,name in ipairs(request) do
                pending[name]=nil
                if ok and result~=false then loaded[name]=true end
            end
            if ok and result~=false then NetLog("resources: preloaded "..#request.." peer binks in current room") end
        end)
    end
    for _,name in ipairs(needed) do if not loaded[name] then return false end end
    return true
end

-- Native getters expose an absent StringId as ""; setters use the game's
-- "null" sentinel. In particular an empty SpawnOnDetonate name reaches
-- ProjectileData::Copy(nullptr), whereas vanilla traits use "null" to clear it.
function Buddy.NativePropertyValue(value)
    return value == "" and "null" or value
end

function Buddy.ApplyMirrorProperty(hero, weapon, change, reverse)
    local value = change.ChangeValue
    if not reverse and change.ThingProperty and change.ChangeType~="Multiply" and change.ChangeType~="Add" and change.ChangeType~="MultiplyBase" then
        local ok,base=pcall(GetThingDataValue,{Id=hero.ObjectId,Property=change.ThingProperty})
        if ok then change.CoopBaseValue=base end
    end
    if not reverse and change.ChangeType ~= "Multiply" and change.ChangeType ~= "Add" and change.ChangeType ~= "MultiplyBase" then
        local kind, name, prop = "Weapon", weapon, change.WeaponProperty
        if change.ProjectileProperty ~= nil then
            kind, name, prop = "Projectile", change.ProjectileName, change.ProjectileProperty
            if name == nil then name = GetBaseDataValue({ Type = "Weapon", Name = weapon, Property = "Projectile" }) end
        elseif change.EffectProperty ~= nil then kind, name, prop = "Effect", change.EffectName, change.EffectProperty end
        if name ~= nil and prop ~= nil then
            local ok, base = pcall(GetBaseDataValue, { Type = kind, Name = name, Property = prop })
            -- Enum getters return integers while setters expect named tokens.
            -- Their inverse cannot be reconstructed from that scalar. Restore
            -- the native weapon instance instead of feeding a guessed enum.
            if type(value)=="string" and (not ok or type(base)~="string") then
                change.CoopResetWeapon=true
            end
            if ok and (type(base) == "number" or type(base) == "boolean" or type(base) == "string") then
                change.CoopBaseValue = base
            end
        end
    end
    if not reverse and change.UnitProperty ~= nil and change.ChangeType ~= "Multiply" and change.ChangeType ~= "Add" and change.ChangeType ~= "MultiplyBase" then
        local ok, base = pcall(GetUnitDataValue, { Id = hero.ObjectId, Property = change.UnitProperty })
        if ok then change.CoopBaseValue = base end
    end
    if reverse then
        if change.ChangeType == "Multiply" then value = 1 / value
        elseif change.ChangeType == "MultiplyBase" then
            -- Native semantics: current += base * (factor - 1). Restore the
            -- opposite base fraction while preserving other active changes.
            -- Passing the saved base as a factor multiplies it a second time.
            value = 2 - value
        elseif change.ChangeType == "Add" then value = -value
        elseif change.CoopBaseValue ~= nil then value = change.CoopBaseValue
        elseif type(value) == "boolean" then value = not value
        else return end
    end
    value=Buddy.NativePropertyValue(value)
    if change.UnitProperty ~= nil then
        SetUnitProperty({ DestinationId = hero.ObjectId, Property = change.UnitProperty,
            Value = value, ValueChangeType = change.ChangeType })
    elseif change.ThingProperty ~= nil then
        SetThingProperty({ DestinationId = hero.ObjectId, Property = change.ThingProperty,
            Value = value, ValueChangeType = change.ChangeType })
    elseif change.WeaponProperty ~= nil then
        SetWeaponProperty({ WeaponName = weapon, DestinationId = hero.ObjectId,
            Property = change.WeaponProperty, Value = value, ValueChangeType = change.ChangeType })
    elseif change.ProjectileProperty ~= nil then
        SetProjectileProperty({ WeaponName = weapon, DestinationId = hero.ObjectId,
            ProjectileName = change.ProjectileName, ExcludeProjectileName = change.ExcludeProjectileName,
            Property = change.ProjectileProperty, Value = value, ValueChangeType = change.ChangeType })
    elseif change.EffectProperty ~= nil then
        -- Native weapon-producing effects are sent from the owner's actual
        -- fired callback, including charging phases omitted by instant replay.
        if change.EffectProperty=="Active" and value==true
            and (Buddy.IsNativePowerEffect(hero.ObjectId,weapon,change.EffectName)
                or Buddy.IsRelayedHitEffect(hero.ObjectId,weapon,change.EffectName)) then value=false end
        SetEffectProperty({ WeaponName = weapon, DestinationId = hero.ObjectId,
            EffectName = change.EffectName, Property = change.EffectProperty,
            Value = value, ValueChangeType = change.ChangeType })
    end
end

function Buddy.PackArgs(args)
    local records = {}
    for k, v in pairs(args or {}) do
        if type(k) == "string" and not string.find(k, "[|;, ]")
            and k ~= "Id" and k ~= "DestinationId" and k ~= "SourceId" and k ~= "Weapon"
            and k ~= "Name" and k ~= "CoopNetEcho" and string.sub(k, -2) ~= "Id" then
            local value = Buddy.BoonValue(v)
            if type(v) == "table" and #v >= 3 and #v <= 4 then
                local colors = {}
                for _, c in ipairs(v) do colors[#colors + 1] = Buddy.BoonValue(c) or "b0" end
                value = "c" .. table.concat(colors, ",")
            end
            if value ~= nil then records[#records + 1] = k .. "|" .. value end
        end
    end
    table.sort(records)
    return #records > 0 and table.concat(records, ";") or "-"
end

function Buddy.UnpackArgs(payload)
    local args = {}
    local function decode(v)
        local tag, rest = string.sub(v, 1, 1), string.sub(v, 2)
        if tag == "b" then return rest == "1"
        elseif tag == "m" then return tonumber(rest) ~= nil and tonumber(rest) / 10000 or nil
        elseif tag == "s" then return rest
        elseif tag == "x" then return (string.gsub(rest, "%x%x", function(c) return string.char(tonumber(c,16)) end))
        elseif tag == "c" then
            local color = {}
            for n in string.gmatch(rest, "[^,]+") do color[#color + 1] = decode(n) end
            return color
        end
    end
    for rec in string.gmatch(payload or "", "[^;]+") do
        local k, v = string.match(rec, "^([^|]+)|(.+)$")
        if k ~= nil then args[k] = decode(v) end
    end
    return args
end

-- Shared enemy identity maps must be in scope for all relay closures.
local enemyKey = {}
local enemyByKey = {}

function Buddy.WorldDeathWeapons(hero,enemy)
    local names={}
    for _,trait in pairs(hero and hero.Traits or {}) do
        for _,spec in pairs(trait.AddEnemyOnDeathWeapons or {}) do
            if spec.LegalUnits==nil or Contains(spec.LegalUnits,enemy.Name) then names[spec.Weapon]=true end
        end
    end
    return names
end

function Buddy.ApplyWorldDeathWeapons(enemy)
    if Role()~="host" or enemy==nil or enemy.IsDead or enemy.SkipModifiers or enemy.DamageType~="Enemy" then return end
    local wanted={}
    if Buddy.peerDeathRoom==tostring(CurrentRoomName()) then
        for record in string.gmatch(Buddy.peerDeathPayload or "","[^;]+") do
            local weapon,units=string.match(record,"^([^|]+)|(.*)$")
            if weapon then
                local allowed=units==""
                for name in string.gmatch(units,"[^,]+") do if name==enemy.Name then allowed=true end end
                if allowed then wanted[weapon]=true end
            end
        end
    end
    local applied=enemy.CoopPeerDeathWeapons or {}
    local own=Buddy.WorldDeathWeapons(CurrentRun.Hero,enemy)
    for weapon,prior in pairs(applied) do
        if not wanted[weapon] then
            if enemy.OnDeathWeapons and not own[weapon] then enemy.OnDeathWeapons[weapon]=prior.value end
            applied[weapon]=nil
        end
    end
    for weapon in pairs(wanted) do
        if not applied[weapon] then
            applied[weapon]={value=enemy.OnDeathWeapons and enemy.OnDeathWeapons[weapon] or nil}
            EquipWeapon({Name=weapon,DestinationId=enemy.ObjectId})
            AddOnDeathWeapon(enemy,weapon)
        end
    end
    enemy.CoopPeerDeathWeapons=applied
end

function Buddy.PumpWorldDeathWeapons()
    if CurrentRun==nil or CurrentDeathAreaRoom~=nil or Role()~="host" then return end
    for _,enemy in pairs(ActiveEnemies or {}) do Buddy.ApplyWorldDeathWeapons(enemy) end
end

function Buddy.OnProperty(text)
    local serial, room, kind, payload = string.match(text, "^BU (%d+) (%S+) ([WPEUT]) (%S+)$")
    if serial == nil then return false end
    Buddy.propertySeen = Buddy.propertySeen or {}
    if Buddy.propertySeen[serial] then return true end
    Buddy.propertySeen[serial] = true
    if room ~= tostring(CurrentRoomName()) then return true end
    Buddy.propertyQueue=Buddy.propertyQueue or {}
    Buddy.propertyQueue[#Buddy.propertyQueue+1]={room=room,kind=kind,payload=payload,serial=tonumber(serial),at=_worldTime or 0}
    return true
end

function Buddy.PlayProperty(event)
    local room,kind,payload=event.room,event.kind,event.payload
    local peer = CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil
    if peer == nil or not IsPlaced(peer.ObjectId) or room ~= tostring(CurrentRoomName()) then return false end
    local args = Buddy.UnpackArgs(payload)
    if args.Property == nil then return true end
    if kind=="U" and (args.Property=="Magnetism" or args.Property=="FriendlyToPlayer") then return true end
    if kind ~= "U" and kind ~= "T" then
        if args.WeaponName == nil then return true end
        Buddy.NoAimLine(peer.ObjectId, args.WeaponName)
    end
    if Buddy.propertyBody~=peer.ObjectId or Buddy.propertyRoom~=CurrentRun.CurrentRoom then
        Buddy.propertyBody=peer.ObjectId Buddy.propertyRoom=CurrentRun.CurrentRoom Buddy.propertyLast={}
    end
    local propertyKey=kind.."/"..tostring(args.WeaponName).."/"..tostring(args.ProjectileName)
        .."/"..tostring(args.EffectName).."/"..args.Property
    local absolute=args.ValueChangeType==nil or args.ValueChangeType=="Absolute"
    if absolute and event.serial and event.serial<(Buddy.propertyLast[propertyKey] or -1) then return true end
    args.DestinationId, args.CoopNetEcho = peer.ObjectId, true
    args.Value=Buddy.NativePropertyValue(args.Value)
    if kind=="E" and args.Property=="Active" and args.Value==true
        and (Buddy.IsNativePowerEffect(peer.ObjectId,args.WeaponName,args.EffectName)
            or Buddy.BoonRelaysHitEffect(peer.ObjectId,args.WeaponName,args.EffectName)) then args.Value=false end
    if args.TargetKey ~= nil then
        local target = args.TargetKey == "@" and peer or enemyByKey[args.TargetKey]
        if target == nil then return false end
        args.Value, args.TargetKey = target.ObjectId, nil
    end
    local fn = kind == "W" and SetWeaponProperty or (kind == "P" and SetProjectileProperty
        or (kind == "U" and SetUnitProperty or (kind == "T" and SetThingProperty or SetEffectProperty)))
    local ok = pcall(fn, args)
    if ok and absolute and event.serial then Buddy.propertyLast[propertyKey]=event.serial end
    NetLog("properties: " .. kind .. " " .. tostring(args.WeaponName or "hero") .. "." .. args.Property .. " played=" .. tostring(ok))
    return ok
end

-- Commands that operate on a projectile must follow its native creation,
-- not merely an accepted FireWeaponFromUnit request. Native callbacks may
-- finish after the Lua update that first received the shot.
function Buddy.OutgoingActions()
    local context=CurrentRun and CurrentRun.CurrentRoom
    if Buddy.outActionContext~=context or type(Buddy.actionHistory)~="table" then
        Buddy.outActionContext=context
        Buddy.actionHistory={}
        Buddy.lastActionByWeapon={}
        Buddy.actionByVolley={}
        Buddy.outProjectileDeaths={}
        Buddy.projectileHistory={}
        Buddy.powerRequests={}
        Buddy.nativePowerKinds={}
    end
    Buddy.powerRequests=Buddy.powerRequests or {}
    Buddy.nativePowerKinds=Buddy.nativePowerKinds or {}
    return Buddy.actionHistory,Buddy.lastActionByWeapon
end

function Buddy.PublishNativeAction(weapon,volley,makePacket,deferred)
    local history,latest=Buddy.OutgoingActions()
    Buddy.actionSerial=(Buddy.actionSerial or 0)+1
    local serial=Buddy.actionSerial
    local room=tostring(CurrentRoomName())
    local packet=not deferred and makePacket(serial,room) or nil
    local record={serial=serial,packet=packet,room=room,createdAt=_worldTime or 0,sentAt=_worldTime or 0,
        makePacket=deferred and makePacket or nil}
    history[serial]=record
    history[serial-128]=nil
    latest[weapon]=record
    if type(volley)=="number" then
        Buddy.actionByVolley[weapon.."/"..volley]=record
    end
    if Buddy.GunCriticalPublished then Buddy.GunCriticalPublished(record,weapon,volley)end
    if packet then
        if Buddy.FlushGunCriticalRecord then Buddy.FlushGunCriticalRecord(record)end
        NetSend(packet)
    end
end

function Buddy.PublishAim(weapon,x,y,volley,chargeTime,chargeRemaining,move,frame,powerShot,dashAttack)
    chargeTime = math.max(0, chargeTime or 0)
    chargeRemaining = math.max(0, math.min(chargeTime, chargeRemaining or 0))
    local deferred=frame and frame.pendingOwner~=nil
    Buddy.PublishNativeAction(weapon,volley,function(serial,room)
        if deferred then
            local fx,fy,tx,ty,angle=NetWeaponFireFrame(frame.pendingOwner,weapon,frame.volley)
            frame=fx and {fx=fx,fy=fy,tx=tx,ty=ty,angle=angle} or nil
            if frame then x,y=frame.tx,frame.ty end
        end
        local packet = string.format("AM %s %s %d %d %d %d %d %d %d",weapon,room,
            math.floor(x+0.5),math.floor(y+0.5),Buddy.boonVersion or 0,serial,
            math.floor((chargeTime or 0)*1000000+0.5),
            math.floor((chargeRemaining or 0)*1000000+0.5),move and math.floor(move*10000+0.5) or -1)
        if frame then
            packet="AM2"..string.sub(packet,3)..string.format(" %d %d %d %d %d",
                math.floor(frame.fx*1000+0.5),math.floor(frame.fy*1000+0.5),
                math.floor(frame.tx*1000+0.5),math.floor(frame.ty*1000+0.5),math.floor(frame.angle*1000000+0.5))
        end
        if powerShot and weapon == "BowWeapon" and chargeTime > 0 and chargeRemaining == 0 and Buddy.HasPeerFeature("BP1") then
            packet = packet .. " P"
        end
        if dashAttack and weapon=="SwordWeaponDash" and Buddy.HasPeerFeature("SC3") then
            packet=packet..string.format(" D%d %d",dashAttack.serial,dashAttack.milliseconds)
        end
        return packet
    end,deferred)
end

-- FireWeaponFromUnit queues one request per weapon; another Lua call replaces
-- that request before native update. Retain the latest specification, then
-- publish only the native shots that actually happened (including burst shots).
function Buddy.RememberPower(args,hero)
    -- Room scripts also fire weapons from the hero (for example RubbleFall).
    -- Each world already owns those events. Retain only powers granted to
    -- this hero, including native WEAPON_FIRE effects which have no list entry.
    if not args or not hero or not args.Weapon then return end
    if not Buddy.PowerIsRelayed(hero,args.Weapon) and not Buddy.NativePowerEffect(hero,args.Weapon) then
        if Buddy.powerRequests then Buddy.powerRequests[args.Weapon] = nil end
        return
    end
    Buddy.OutgoingActions()
    local key=args.DestinationId and enemyKey[args.DestinationId] or nil
    local bombs=Buddy.gunBombs
    local bomb=bombs and args.DestinationId and bombs.ownedById[args.DestinationId]
    if bomb and Buddy.GunBombRecord(bomb.enemy)==bomb and (args.Weapon=="GunBombImmolation" or args.Weapon=="GunBombWeapon") then
        key="@GB"..bomb.serial
    elseif key==nil and args.FireFromTarget and args.DestinationId and GetClosest then
        local near=GetClosest({Id=args.DestinationId,DestinationName="EnemyTeam",Distance=400})
        key=near and near~=0 and enemyKey[near] or nil
    end
    local at=args.DestinationId and GetLocation({Id=args.DestinationId}) or nil
    at=at or GetLocation({Id=hero.ObjectId})
    if not at then return end
    local copy={}
    for k,v in pairs(args) do copy[k]=v end
    if bomb and key=="@GB"..bomb.serial then
        copy.CoopBombToken,copy.CoopBombScope=bombs.peerToken or 0,Buddy.GunBombScope()
    end
    Buddy.powerRequests[args.Weapon]={key=key or "-",x=at.X,y=at.Y,
        fromTarget=args.FireFromTarget and 1 or 0,args=copy}
end

function Buddy.PublishPower(weapon,volley,native)
    Buddy.OutgoingActions()
    local request=Buddy.powerRequests[weapon]
    if not request and native then
        local hero=MyHero()
        if Buddy.NativePowerEffect(hero,weapon) then
            local x,y=native.TargetX,native.TargetY
            if type(x)~="number" or type(y)~="number" or (x==0 and y==0) then
                local at=GetLocation({Id=hero.ObjectId})
                if at then x,y=at.X,at.Y end
            end
            if type(x)=="number" and type(y)=="number" then
                request={key="-",x=x,y=y,fromTarget=0,args={AutoEquip=true}}
            end
        end
    end
    if not request then return false end
    Buddy.SendBoons()
    local stats=Buddy.powerStats
    stats.stamp=stats.stamp+1
    stats.sent=stats.sent+1
    Buddy.PublishNativeAction(weapon,volley,function(serial,room)
        local args={}
        for k,v in pairs(request.args) do args[k]=v end
        args.CoopRoom,args.CoopBoons,args.CoopAction=room,Buddy.boonVersion or 0,serial
        return string.format("O %d %s %s %d %d %d %s",stats.stamp,weapon,request.key,
            request.fromTarget,math.floor(request.x+0.5),math.floor(request.y+0.5),Buddy.PackArgs(args))
    end)
    if stats.sent<=5 or stats.sent%25==0 then
        NetLog("powers: native "..weapon.." at "..request.key.." ("..stats.sent..")")
    end
    return true
end

function Buddy.OnAimRetry(text)
    local command,serial,room=string.match(text,"^(A[AF]) (%d+) (%S+)$")
    if not serial then return false end
    if room~=tostring(CurrentRoomName()) then return true end
    local history,latest=Buddy.OutgoingActions()
    serial=tonumber(serial)
    local record=history[serial]
    if not record then
        for _,entry in pairs(latest) do if entry.serial==serial then record=entry break end end
    end
    if record and record.room==room then
        if command=="AA" then record.acked=true elseif record.packet then NetSend(record.packet) end
    end
    return true
end

function Buddy.RetryActions()
    local history=Buddy.OutgoingActions()
    local now=_worldTime or 0
    for _,record in pairs(history) do
        if record.makePacket and now>record.createdAt then
            record.packet=record.makePacket(record.serial,record.room)
            record.makePacket=nil
            if Buddy.FlushGunCriticalRecord then Buddy.FlushGunCriticalRecord(record)end
            NetSend(record.packet)
            record.sentAt=now
        end
        -- Retry transient transport loss, never replay an old animation after
        -- a long peer pause. A dependent method can still request its action.
        if record.packet and not record.acked and now-record.createdAt<=2 and now-record.sentAt>=0.1 then
            NetSend(record.packet)
            record.sentAt=now
        end
    end
end

function Buddy.IncomingActions()
    local context=CurrentRun and CurrentRun.CurrentRoom
    local state=Buddy.inActions
    if not state or state.context~=context then
        state={context=context,seen={},done={},pending={},volleys={},projectileSeen={},projectileDone={},projectilePending={},nativeDeaths={},consumedDeaths={}}
        Buddy.inActions=state
    end
    return state
end

-- A second native request for the same weapon would overwrite the first
-- before its fired callback. Submit the next action only after that callback.
function Buddy.NativeActionReady(shot)
    local queue=Buddy.IncomingActions().pending[shot.weapon]
    local prior=queue and queue[1]
    -- A missing fired callback must not hold the entire peer FIFO for the
    -- rest of the room. Only ordinary sword swings have this short lifetime.
    -- Keep seen intact: never fire the same serial again or invent an ACK.
    if prior and prior.swordSubmittedAt and (_worldTime or 0)-prior.swordSubmittedAt>=2 then
        Buddy.CancelNativeAction(prior)
        NetLog("aim: released unconfirmed swing "..prior.weapon.."/"..prior.serial)
    end
    return not queue or #queue==0
end

function Buddy.BeginNativeAction(id,shot)
    if not shot.serial or shot.nativeQueued then return end
    local state=Buddy.IncomingActions()
    local queue=state.pending[shot.weapon] or {}
    state.pending[shot.weapon]=queue
    queue[#queue+1]=shot
    if shot.weapon=="SwordWeapon" or shot.weapon=="SwordWeapon2" or shot.weapon=="SwordWeapon3" then
        shot.swordSubmittedAt=_worldTime
    end
    shot.nativeQueued=true
end

function Buddy.CancelNativeAction(shot)
    if not shot.serial or not shot.nativeQueued then return end
    local queue=Buddy.IncomingActions().pending[shot.weapon] or {}
    for i,entry in ipairs(queue) do if entry==shot then table.remove(queue,i) break end end
    shot.nativeQueued=nil
end

function Buddy.NativeActionFired(weapon,volley)
    local state=Buddy.IncomingActions()
    local queue=state.pending[weapon]
    if queue and #queue>0 then
        local shot=table.remove(queue,1)
pcall(Buddy.FinishShot,shot)
        state.done[shot.serial]=true
        state.volleys[shot.serial]=volley
        if Buddy.GunCriticalNativeFired then Buddy.GunCriticalNativeFired(shot,weapon,volley)end
        NetSend("AA "..shot.serial.." "..tostring(CurrentRoomName()))
        shot.nativeQueued=nil
    end
end

function Buddy.QueueWeaponMethod(args)
    Buddy.OutgoingActions()
    -- A failed fire may request recall BEFORE the next native fired callback.
    -- Capture the actions that exist now; a no-op on the owner must not recall
    -- a projectile created later on the copy.
    local action
    for key, record in pairs(Buddy.actionByVolley) do
        if string.sub(key, 1, #args.CoopWeapon + 1) == args.CoopWeapon .. "/"
            and (action == nil or record.serial > action.serial) then
            local live = true
            for _, death in ipairs(Buddy.outProjectileDeaths) do
                if death.last and key == death.weapon .. "/" .. death.volley then live = false break end
            end
            if live then action = record end
        end
    end
    if action == nil then return end
    args.CoopAfterAction = action.serial
    Buddy.outWeaponMethods=Buddy.outWeaponMethods or {}
    Buddy.outWeaponMethods[#Buddy.outWeaponMethods+1]={args=args,context=CurrentRun.CurrentRoom}
end

function Buddy.FlushWeaponMethods()
    if not CurrentRun or not CurrentRun.CurrentRoom then Buddy.outWeaponMethods={} return end
    Buddy.OutgoingActions()
    local queue=Buddy.outWeaponMethods or {}
    Buddy.outWeaponMethods={}
    for _,entry in ipairs(queue) do
        if entry.context==CurrentRun.CurrentRoom then
            local args=entry.args
            Buddy.visualSerial=(Buddy.visualSerial or 0)+1
            NetSend("VX "..Buddy.visualSerial.." "..tostring(CurrentRoomName()).." M @ "
                ..args.CoopWeapon.." "..Buddy.PackArgs(args))
        end
    end
end

function Buddy.NativeMethodReady(args,event)
    local serial=args.CoopAfterAction
    if serial==nil then return true end
    local state=Buddy.IncomingActions()
    if state.done[serial] then return true end
    if not state.seen[serial] and (_worldTime or 0)-(event.askedAt or -99)>=0.05 then
        NetSend("AF "..serial.." "..tostring(CurrentRoomName()))
        event.askedAt=_worldTime or 0
    end
    return false
end

-- Owner-authoritative completion uses native volley/index identity. It
-- covers the projectiles and descendants of every replicated attack, without
-- guessing lifetimes or clearing unrelated projectiles by weapon name.
do
function Buddy.PeerFeatures()
 local stats=type(NetStats)=="function"and NetStats()or{}
 local role=stats.Role or"none"local session=stats.PeerSession
 if type(session)~="string"or not session:match("^%d+$")then session="0"end
 local connected=stats.PeerKnown==true and session~="0"and(role=="host"or role=="client")
 -- Native PeerSession is a decimal string. Converting its uint64 value to a
 -- Lua number would merge distinct sessions above2^53 and retain stale flags.
 local key=role.."/"..tostring(stats.Peer or"").."/"..session.."/"..tostring(connected)
 local state=Buddy.peerFeatures
 if not state or state.key~=key then
  state={key=key,connected=connected,session=session,X5=false,PL2=false,SR1=false,GC1=false,BC1=false,BP1=false,SC1=false,SC2=false,SC3=false,SC4=false,SP1=false,SP2=false,SP3=false,SP4=false,FT1=false,SH1=false,PF1=false,CF1=false,AC1=false,lastSent=-math.huge}
  Buddy.peerFeatures=state
  if Buddy.gunCritical and type(Buddy.GunCriticalState)=="function"then Buddy.GunCriticalState()end
 end
 return state
end
function Buddy.HasPeerFeature(name)
 local state=Buddy.PeerFeatures()
 if not state.connected or state[name]~=true then return false end
 if name=="SR1" then return Buddy.ShieldReturnReady() end
 if name=="GC1" then return type(Buddy.GunCriticalReady)=="function"and Buddy.GunCriticalReady() end
 if name=="PF1" then return state.PL2 and type(NetArtemisSupportImpactReady)=="function" and NetArtemisSupportImpactReady() end
 if name=="CF1" then return state.PL2 and type(NetStockCastImpactReady)=="function" and NetStockCastImpactReady() end
 if name=="AC1" then
  return state.PL2 and Buddy.HasPeerFeature("GC1")
   and type(NetArtemisCastImpactReady)=="function" and NetArtemisCastImpactReady()
   and type(NetArtemisCastCriticalReady)=="function" and NetArtemisCastCriticalReady()
 end
 if name=="BP1" then return type(NetSetReplayBowPowerShot)=="function" end
 if name=="BC1" then
  return state.GC1 and type(NetBowCriticalReady)=="function" and NetBowCriticalReady() and
    type(Buddy.GunCriticalReady)=="function" and Buddy.GunCriticalReady()
 end
 if name=="SC1" then
  return state.GC1 and type(NetSwordCriticalReady)=="function" and NetSwordCriticalReady() and
    type(Buddy.GunCriticalReady)=="function" and Buddy.GunCriticalReady()
 end
 if name=="SC2" then
  return Buddy.HasPeerFeature("SC1") and type(NetSwordComboCriticalReady)=="function" and NetSwordComboCriticalReady()
 end
 if name=="SC3" then
  return Buddy.HasPeerFeature("SC1") and type(NetSwordDashCriticalReady)=="function" and NetSwordDashCriticalReady()
 end
 if name=="SC4" then
  return Buddy.HasPeerFeature("SC1") and type(NetSwordSpecialCriticalReady)=="function" and NetSwordSpecialCriticalReady()
 end
 if name=="SP1" then
  return Buddy.HasPeerFeature("GC1") and type(NetSpearCriticalReady)=="function" and NetSpearCriticalReady()
 end
 if name=="SP2" then
  return Buddy.HasPeerFeature("SP1") and type(NetSpearComboCriticalReady)=="function" and NetSpearComboCriticalReady()
 end
 if name=="SP3" then
  return Buddy.HasPeerFeature("GC1") and type(NetSpearSpecialCriticalReady)=="function" and NetSpearSpecialCriticalReady()
 end
 if name=="SP4" then
  return Buddy.HasPeerFeature("GC1") and type(NetSpearReturnCriticalReady)=="function" and NetSpearReturnCriticalReady()
 end
 if name=="FT1" then
  return Buddy.HasPeerFeature("GC1") and type(NetFistCriticalReady)=="function" and NetFistCriticalReady()
 end
 if name=="SH1" then
  return Buddy.HasPeerFeature("GC1") and type(NetShieldPrimaryCriticalReady)=="function" and NetShieldPrimaryCriticalReady()
 end
 return true
end
function Buddy.SendPeerFeatures(state)
 if not state.connected then return end
 local impact=type(NetProjectileImpactReady)=="function"and NetProjectileImpactReady()
 NetSend("HCAP 1 "..(impact and"1"or"0"))
 if type(NetArtemisSupportImpactReady)=="function" then NetSend("HCAPO 1 "..(impact and NetArtemisSupportImpactReady() and"1"or"0")) end
 if type(NetStockCastImpactReady)=="function" then NetSend("HCAPO 2 "..(impact and NetStockCastImpactReady() and"1"or"0")) end
 NetSend("HCAPR 1 "..(Buddy.ShieldReturnReady()and"1"or"0"))
 local critical=type(Buddy.GunCriticalReady)=="function"and Buddy.GunCriticalReady()
 NetSend("HCAPG 1 "..(critical and"1"or"0"))
 if type(NetArtemisCastImpactReady)=="function" and type(NetArtemisCastCriticalReady)=="function" then
  NetSend("HCAPO 3 "..(impact and critical and NetArtemisCastImpactReady() and NetArtemisCastCriticalReady() and"1"or"0"))
 end
 if type(NetBowCriticalReady)=="function" then NetSend("HCAPB 1 "..(critical and NetBowCriticalReady() and"1"or"0")) end
 if type(NetSwordCriticalReady)=="function" then NetSend("HCAPS 1 "..(critical and NetSwordCriticalReady() and"1"or"0")) end
 if type(NetSwordComboCriticalReady)=="function" then NetSend("HCAPS 2 "..(critical and NetSwordComboCriticalReady() and"1"or"0")) end
 if type(NetSwordDashCriticalReady)=="function" then NetSend("HCAPS 3 "..(critical and NetSwordDashCriticalReady() and"1"or"0")) end
 if type(NetSwordSpecialCriticalReady)=="function" then NetSend("HCAPS 4 "..(critical and NetSwordSpecialCriticalReady() and"1"or"0")) end
 if type(NetSpearCriticalReady)=="function" then NetSend("HCAPT 1 "..(critical and NetSpearCriticalReady() and"1"or"0")) end
 if type(NetSpearComboCriticalReady)=="function" then NetSend("HCAPT 2 "..(critical and NetSpearComboCriticalReady() and"1"or"0")) end
 if type(NetSpearSpecialCriticalReady)=="function" then NetSend("HCAPT 3 "..(critical and NetSpearSpecialCriticalReady() and"1"or"0")) end
 if type(NetSpearReturnCriticalReady)=="function" then NetSend("HCAPT 4 "..(critical and NetSpearReturnCriticalReady() and"1"or"0")) end
 if type(NetFistCriticalReady)=="function" then NetSend("HCAPF 1 "..(critical and NetFistCriticalReady() and"1"or"0")) end
 if type(NetShieldPrimaryCriticalReady)=="function" then NetSend("HCAPH 1 "..(critical and NetShieldPrimaryCriticalReady() and"1"or"0")) end
 if type(NetSetReplayBowPowerShot)=="function" then NetSend("HCAPP 1 1") end
 state.lastSent=_worldTime or 0
end
function Buddy.PumpPeerFeatures()
 local state=Buddy.PeerFeatures()local now=_worldTime or 0
 if state.connected and(now<state.lastSent or now-state.lastSent>=0.5)then Buddy.SendPeerFeatures(state)end
end
function Buddy.OnPeerFeatures(text)
 if type(text)~="string"then return false end
 local support=text:match("^HCAPO 1 ([01])$")
 local cast=text:match("^HCAPO 2 ([01])$")
 local artemisCast=text:match("^HCAPO 3 ([01])$")
 if support or cast or artemisCast then
  local state=Buddy.PeerFeatures()
  if state.connected then
   if support then state.PF1=support=="1"
   elseif cast then state.CF1=cast=="1"
   else
    state.AC1=artemisCast=="1"
    if Buddy.gunCritical and type(Buddy.GunCriticalState)=="function"then Buddy.GunCriticalState()end
   end
  end
  return true
 end
 local powerShot=text:match("^HCAPP 1 ([01])$")
 if powerShot then
  local state=Buddy.PeerFeatures()
  if state.connected then state.BP1=powerShot=="1" end
  return true
 end
 local critical=text:match("^HCAPG 1 ([01])$")
 if critical then local state=Buddy.PeerFeatures()if state.connected then state.GC1=critical=="1"if Buddy.gunCritical and type(Buddy.GunCriticalState)=="function"then Buddy.GunCriticalState()end end return true end
 local bow=text:match("^HCAPB 1 ([01])$")
 local sword=text:match("^HCAPS 1 ([01])$")
 local combo=text:match("^HCAPS 2 ([01])$")
 local dash=text:match("^HCAPS 3 ([01])$")
 local special=text:match("^HCAPS 4 ([01])$")
 local spear=text:match("^HCAPT 1 ([01])$")
 local spearCombo=text:match("^HCAPT 2 ([01])$")
 local spearSpecial=text:match("^HCAPT 3 ([01])$")
 local spearReturn=text:match("^HCAPT 4 ([01])$")
 local fist=text:match("^HCAPF 1 ([01])$")
 local shield=text:match("^HCAPH 1 ([01])$")
 if bow or sword or combo or dash or special or spear or spearCombo or spearSpecial or spearReturn or fist or shield then
  local state=Buddy.PeerFeatures()
  if state.connected then
   if bow then state.BC1=bow=="1"
   elseif sword then state.SC1=sword=="1"
   elseif combo then state.SC2=combo=="1"
   elseif dash then state.SC3=dash=="1"
   elseif special then state.SC4=special=="1"
   elseif spear then state.SP1=spear=="1"
   elseif spearCombo then state.SP2=spearCombo=="1"
   elseif spearSpecial then state.SP3=spearSpecial=="1"
   elseif spearReturn then state.SP4=spearReturn=="1"
   elseif fist then state.FT1=fist=="1"
   else state.SH1=shield=="1" end
   if Buddy.gunCritical and type(Buddy.GunCriticalState)=="function" then Buddy.GunCriticalState() end
  end
  return true
 end
 local returns=text:match("^HCAPR 1 ([01])$")
 if returns then local state=Buddy.PeerFeatures()if state.connected then state.SR1=returns=="1"end return true end
 local damage,impact=text:match("^HCAP ([01]) ([01])$")
 if not damage then return false end
 local state=Buddy.PeerFeatures()
 if state.connected then
  state.X5=damage=="1"
  local impactChanged=state.PL2~=(impact=="1")
  state.PL2=impact=="1"
  if impactChanged and state.AC1 and Buddy.gunCritical and type(Buddy.GunCriticalState)=="function"then Buddy.GunCriticalState()end
  if not state.answered then state.answered=true Buddy.SendPeerFeatures(state)end
 end
 return true
end
function Buddy.EncodeDamagePacket(stamp,key,args,amount,health,armor,shields,revision,absolute)
 if Buddy.HasPeerFeature("X5")then
  local kind,name=Buddy.SourceDamageActor(args)
  return string.format("X5 %d %s %d %d %s %d %d %d %d %d %s %s",stamp,key,math.floor(amount*100+0.5),
   args.IsCrit and 1 or 0,args.SourceWeapon or"-",health,armor,shields,revision or 0,absolute or -1,kind,name)
 end
 local packet=string.format("X3 %d %s %d %d %s %d %d %d",stamp,key,math.floor(amount*100+0.5),
  args.IsCrit and 1 or 0,args.SourceWeapon or"-",health,armor,shields)
 if Role()=="host"and revision~=nil then
  packet=string.gsub(packet,"^X3 ","X4 ")..string.format(" %d %d",revision,absolute)
 end
 return packet
end
end
do
function Buddy.ShieldReturnReady()
 return type(NetShieldReturnReady)=="function"and type(NetObserveShieldReturn)=="function"
  and type(NetReplayShieldReturn)=="function"and NetShieldReturnReady()==true
end
local function number(text)
 local value=tonumber(text)
 if not value or value<1 or value>9007199254740991 then return nil end
 return value
end
local function incoming()
 local state=Buddy.IncomingActions()
 state.returnRequests=state.returnRequests or{}
 state.returnApplied=state.returnApplied or{}
 state.requiredShieldReturns=state.requiredShieldReturns or{}
 return state
end
local function request(action,room)
 local state=incoming()
 if not state.returnApplied[action]and not state.returnRequests[action]then
  state.returnRequests[action]={room=room,at=_worldTime or 0,askedAt=-math.huge}
 end
 return state
end
function Buddy.ShieldReturnCompletionReady(action,room)
 local state=incoming()
 if not state.requiredShieldReturns[action]or state.returnApplied[action]then return true end
 request(action,room)
 return false
end
function Buddy.OnShieldReturn(text)
 if type(text)~="string"then return false end
 local kind,action,room=text:match("^(RJ[AF]?) (%d+) (%S+)$")
 if kind then
  if not Buddy.HasPeerFeature("SR1")then return true end
  action=number(action)
  if not action or room~=tostring(CurrentRoomName())then return true end
  if kind=="RJA"or kind=="RJF"then
   local history=Buddy.OutgoingActions()local record=history[action]
   if record and record.room==room and record.returnPacket then
    if kind=="RJA"then record.returnAck=true else NetSend(record.returnPacket)end
   end
  elseif kind=="RJ"then
   local state=request(action,room)
   if state.returnApplied[action]then NetSend("RJA "..action.." "..room)end
  end
  return true
 end
 local serial,completionRoom,completionAction,weapon,name,index=text:match("^PLR (%d+) (%S+) (%d+) (%S+) (%S+) (%d+)$")
 if not serial then return false end
 if not Buddy.HasPeerFeature("SR1")then return true end
 serial,completionAction=number(serial),number(completionAction)
 if not serial or not completionAction or completionRoom~=tostring(CurrentRoomName())or weapon~="ShieldThrow"or name~="ShieldThrow"or index~="0"then return true end
 local state=request(completionAction,completionRoom)
 state.requiredShieldReturns[completionAction]=true
 -- Reuse the existing lifecycle identity, native-death acknowledgement and
 -- retry path. Only this negotiated completion adds a return dependency.
 Buddy.OnProjectileLifecycle(string.format("PL %d %s %d ShieldThrow ShieldThrow 0",serial,completionRoom,completionAction))
 return true
end
function Buddy.PumpShieldReturns()
 if not Buddy.HasPeerFeature("SR1")then return end
 local history=Buddy.OutgoingActions()local now=_worldTime or 0 local hero=MyHero()
 if not hero or not hero.ObjectId then return end
 for key,record in pairs(Buddy.actionByVolley)do
  local volley=key:match("^ShieldThrow/(%d+)$")
  if volley and not record.returnObserved and NetObserveShieldReturn(hero.ObjectId,tonumber(volley))then
   record.returnObserved=true
   record.returnPacket=string.format("RJ %d %s",record.serial,record.room)
   record.returnSentAt=now record.returnUntil=now+20
   NetSend(record.returnPacket)
  end
 end
 for _,record in pairs(history)do
  if record.returnPacket and not record.returnAck and now<=record.returnUntil and now-record.returnSentAt>=0.1 then
   NetSend(record.returnPacket)record.returnSentAt=now
  end
 end
 local state=incoming()local peer=CurrentRun and rawget(CurrentRun,"Hero2")
 for action,event in pairs(state.returnRequests)do
  if event.room~=tostring(CurrentRoomName())or now-event.at>20 then
   state.returnRequests[action]=nil
   if event.room==tostring(CurrentRoomName())then NetLog("shield-return: native transition timed out "..action)end
  else
   local volley=state.volleys[action]local applied=false
   if state.done[action]and type(volley)=="number"and peer and IsPlaced(peer.ObjectId)then
    local identity=Buddy.ProjectileIdentity("ShieldThrow",volley,0,"ShieldThrow")
    if(state.nativeDeaths[identity]or 0)>0 then
     applied=true
    elseif not event.failed then
     local result=NetReplayShieldReturn(peer.ObjectId,volley)
     if result==1 or result==2 then applied=true
     elseif result==-3 then event.failed=true NetLog("shield-return: native owner selection failed "..action)end
    end
   end
   if applied then
    state.returnApplied[action]=true state.returnRequests[action]=nil
    NetSend("RJA "..action.." "..event.room)
   elseif now-event.askedAt>=0.1 then
    if not state.seen[action]then NetSend("AF "..action.." "..event.room)end
    NetSend("RJF "..action.." "..event.room)event.askedAt=now
   end
  end
 end
end
end

do
local function integer(text,maximum)
 local n=tonumber(text)
 if not n or n~=n or n<1 or n>(maximum or 9007199254740991)or math.floor(n)~=n then return nil end
 return n
end
local function validKey(key)return type(key)=="string"and #key>0 and #key<=512 and key~="-"and key~="@"and not key:find("%s")end
local function criticalFeature(weapon)
 if weapon=="GunWeapon" then return "GC1" end
 if weapon=="BowWeapon" then return "BC1" end
 if weapon=="SwordWeapon" then return "SC1" end
 if weapon=="SwordWeapon2" or weapon=="SwordWeapon3" then return "SC2" end
 if weapon=="SwordWeaponDash" then return "SC3" end
 if weapon=="SwordParry" then return "SC4" end
 if weapon=="SpearWeapon" then return "SP1" end
 if weapon=="SpearWeapon2" or weapon=="SpearWeapon3" then return "SP2" end
 if weapon=="SpearWeaponThrow" then return "SP3" end
 if weapon=="SpearWeaponThrowReturn" then return "SP4" end
 if weapon=="FistWeapon" then return "FT1" end
 if weapon=="ShieldWeapon" then return "SH1" end
 if weapon=="RangedWeapon" then return "AC1" end
end
local function criticalPeer(weapon)
 local feature=criticalFeature(weapon)
 return feature and Buddy.HasPeerFeature(feature)
end
function Buddy.GunCriticalReady()
 return type(NetGunCriticalReady)=="function"and type(NetCurrentGunCritical)=="function"
  and type(NetSourceGunCriticalBirth)=="function"and type(NetBindGunCriticalAction)=="function"
  and type(NetProvideGunCritical)=="function"and type(NetResetGunCritical)=="function"and NetGunCriticalReady()==true
end
function Buddy.GunCriticalState()
 local features=Buddy.PeerFeatures()local run=CurrentRun local room=run and run.CurrentRoom local peer=run and rawget(run,"Hero2")
 local artemisCast=criticalPeer("RangedWeapon")
 local key=features.key.."/"..tostring(features.GC1).."/"..tostring(features.BC1).."/"..tostring(features.SC1).."/"..tostring(features.SC2).."/"..tostring(features.SC3).."/"..tostring(features.SC4).."/"..tostring(features.SP1).."/"..tostring(features.SP2).."/"..tostring(features.SP3).."/"..tostring(features.SP4).."/"..tostring(features.FT1).."/"..tostring(features.SH1).."/"..tostring(artemisCast).."/"..tostring(Buddy.GunCriticalReady()).."/"..tostring(run).."/"..tostring(room).."/"..tostring(peer and peer.ObjectId)
 local state=Buddy.gunCritical
 if not state or state.key~=key then
  state={key=key,room=tostring(CurrentRoomName()),sourcePending={},requests={},requestOrder={},bindings={},done={},failed={},weapons={},actionOrder={}}
  Buddy.gunCritical=state
  if type(NetResetGunCritical)=="function"then
   local owner=features.GC1 and Buddy.GunCriticalReady() and peer and peer.ObjectId or 0
   local bowOwner=criticalPeer("BowWeapon") and peer and peer.ObjectId or 0
   local swordOwner=criticalPeer("SwordWeapon") and peer and peer.ObjectId or 0
   local comboOwner=criticalPeer("SwordWeapon2") and peer and peer.ObjectId or 0
   local dashOwner=criticalPeer("SwordWeaponDash") and peer and peer.ObjectId or 0
   local spearOwner=criticalPeer("SpearWeapon") and peer and peer.ObjectId or 0
   local fistOwner=criticalPeer("FistWeapon") and peer and peer.ObjectId or 0
   local shieldOwner=criticalPeer("ShieldWeapon") and peer and peer.ObjectId or 0
   local specialOwner=criticalPeer("SwordParry") and peer and peer.ObjectId or 0
   local spearComboOwner=criticalPeer("SpearWeapon2") and peer and peer.ObjectId or 0
   local artemisCastOwner=artemisCast and peer and peer.ObjectId or 0
   local spearSpecialOwner=criticalPeer("SpearWeaponThrow") and peer and peer.ObjectId or 0
   local spearReturnOwner=criticalPeer("SpearWeaponThrowReturn") and peer and peer.ObjectId or 0
   NetResetGunCritical(owner,bowOwner,swordOwner,comboOwner,dashOwner,spearOwner,fistOwner,shieldOwner,specialOwner,spearComboOwner,artemisCastOwner,spearSpecialOwner,spearReturnOwner)
  end
 end
 return state
end
local function rememberWeapon(state,action,weapon)
 if not state.weapons[action]then
  state.actionOrder[#state.actionOrder+1]=action
  if #state.actionOrder>128 then local oldest=table.remove(state.actionOrder,1)state.weapons[oldest]=nil state.bindings[oldest]=nil end
 end
 state.weapons[action]=weapon
end
local function queueSource(record,event,state)
 -- Both aim formats identify the same qualified native action. An exact
 -- constructor generation is still required when the aim uses fallback AM.
 if not record or record.room~=state.room or record.gunCriticalGeneration~=event.generation or not record.packet or
    not record.packet:match("^AM2? "..event.weapon.." ")then return false end
 record.gunCriticalPackets=record.gunCriticalPackets or{}
 local entry=record.gunCriticalPackets[event.enemy]
 if entry and entry.epoch==state.key then
  if entry.critical~=event.critical or entry.base~=event.base then NetLog("gun-critical: contradictory source hit for action "..record.serial)end
  return true
 end
 local packet=string.format("GC %d %s %s %d %d",record.serial,record.room,event.enemy,event.critical and 1 or 0,event.base)
 entry={packet=packet,critical=event.critical,base=event.base,epoch=state.key,at=_worldTime or 0,sentAt=_worldTime or 0}
 record.gunCriticalPackets[event.enemy]=entry NetSend(packet)return true
end
function Buddy.GunCriticalPublished(record,weapon,volley)
 if not criticalFeature(weapon)or type(volley)~="number"or not Buddy.GunCriticalReady()then return end
 local hero=MyHero()
 if hero then record.gunCriticalGeneration=NetSourceGunCriticalBirth(hero.ObjectId,volley,weapon)end
end
function Buddy.FlushGunCriticalRecord(record)
 if not Buddy.HasPeerFeature("GC1")then return end
 local state=Buddy.GunCriticalState()
 for i=#state.sourcePending,1,-1 do
  local event=state.sourcePending[i]
  if queueSource(record,event,state)then table.remove(state.sourcePending,i)end
 end
end
function Buddy.CaptureGunCritical(victim,args,ours,enemy)
 local weapon=args and args.SourceWeapon
 if not ours or not criticalPeer(weapon)or args.CoopNetEcho or(args.EffectName~=nil and args.EffectName~="")or not validKey(enemy)then return end
 local amount=tonumber(args.DamageAmount)or 0;if amount<=0 or amount~=amount then return end
 local state=Buddy.GunCriticalState()local hero=MyHero()
 local volley,index,critical,base,generation=NetCurrentGunCritical(hero.ObjectId,victim.ObjectId,weapon)
 if type(volley)~="number"or volley<0 or math.floor(volley)~=volley or index~=0 or type(critical)~="boolean"or not integer(generation)or type(base)~="number"or base~=base or base<=0 or base>1000000 then return end
 local units=math.floor(base*10000+.5);if units<1 then return end
 local event={weapon=weapon,volley=volley,enemy=enemy,critical=critical,base=units,generation=generation,at=_worldTime or 0}
 Buddy.OutgoingActions()
 local record=Buddy.actionByVolley[weapon.."/"..volley]
 if queueSource(record,event,state)then return end
 if #state.sourcePending<128 then state.sourcePending[#state.sourcePending+1]=event else NetLog("gun-critical: source metadata buffer full")end
end
function Buddy.TryGunCriticalRequest(state,id,event)
 local actions=Buddy.IncomingActions()local peer=CurrentRun and rawget(CurrentRun,"Hero2")local binding=state.bindings[event.action]local target=enemyByKey[event.enemy]
 local weapon=state.weapons[event.action]
 if peer and target and target.ObjectId and actions.done[event.action]and criticalPeer(weapon)and binding and(binding.result==1 or binding.result==2)then
  local result=NetProvideGunCritical(peer.ObjectId,binding.volley,0,target.ObjectId,event.action,event.critical,event.base/10000)
  if result==1 or result==2 or result==3 or result==4 then
   state.done[id]=true state.requests[id]=nil NetSend("GCA "..event.action.." "..state.room.." "..event.enemy)
  elseif result==-5 or result==-4 or result==-2 then
   state.failed[id]=true state.requests[id]=nil NetSend("GCN "..event.action.." "..state.room.." "..event.enemy)
   NetLog("gun-critical: effect could not be synchronized "..event.action.." ("..result..")")
  end
 elseif weapon and not criticalPeer(weapon)then
  state.failed[id]=true state.requests[id]=nil NetSend("GCN "..event.action.." "..state.room.." "..event.enemy)
 end
end
function Buddy.GunCriticalActionAccepted(action,weapon)
 if integer(action)and Buddy.HasPeerFeature("GC1")then rememberWeapon(Buddy.GunCriticalState(),action,weapon)end
end
function Buddy.GunCriticalForImpact(action,event)
 if not Buddy.ProjectileCriticalAllowed(event.weapon,event.name,event.index) then return nil end
 local decision=action.gunCriticalPackets and action.gunCriticalPackets[event.hit.key]
 if decision and decision.epoch==Buddy.GunCriticalState().key then return decision end
end
function Buddy.ProvideGunCriticalForImpact(event)
 if not Buddy.ProjectileCriticalAllowed(event.weapon,event.name,event.index) then return end
 local state=Buddy.GunCriticalState()
 local hit=event.hit
 local id=event.action.."/"..hit.key
 if not state.done[id] and not state.failed[id] then
  Buddy.TryGunCriticalRequest(state,id,{action=event.action,enemy=hit.key,critical=hit.critical,base=hit.base})
 end
end
function Buddy.GunCriticalNativeFired(shot,weapon,volley)
 if not integer(shot.serial)or not Buddy.HasPeerFeature("GC1")then return end
 local state=Buddy.GunCriticalState()rememberWeapon(state,shot.serial,weapon)
 if not criticalPeer(weapon)then return end
 local peer=CurrentRun and rawget(CurrentRun,"Hero2");if not peer then return end
 local result=NetBindGunCriticalAction(peer.ObjectId,volley,shot.serial,weapon)
 if weapon=="RangedWeapon" and result==-1 then return end
 state.bindings[shot.serial]={volley=volley,result=result}
 if result~=1 and result~=2 then NetLog("gun-critical: actual constructor binding unavailable "..shot.serial)end
 for id,event in pairs(state.requests)do if event.action==shot.serial then Buddy.TryGunCriticalRequest(state,id,event)end end
 for _,event in ipairs(Buddy.IncomingActions().projectilePending) do
  if event.action==shot.serial and event.hit and event.hit.critical~=nil then
   Buddy.ProvideGunCriticalForImpact(event)
  end
 end
end
function Buddy.OnGunCritical(text)
 if type(text)~="string"then return false end
 local kind,action,room,enemy=text:match("^(GC[AFN]) (%d+) (%S+) (%S+)$")
 if kind then
  if not Buddy.HasPeerFeature("GC1")then return true end
  action=integer(action);if not action or room~=tostring(CurrentRoomName())then return true end
  local state=Buddy.GunCriticalState()local history=Buddy.OutgoingActions()local record=history[action]
  if record and record.room==room then
   for key,entry in pairs(record.gunCriticalPackets or{})do
    if entry.epoch==state.key and(enemy==key or kind=="GCF"and enemy=="-")then
     if kind=="GCA"then entry.acked=true elseif kind=="GCN"then entry.failed=true else NetSend(entry.packet)end
    end
   end
  end
  return true
 end
 local crit,base
 action,room,enemy,crit,base=text:match("^GC (%d+) (%S+) (%S+) ([01]) (%d+)$")
 if not action then return false end
 if not Buddy.HasPeerFeature("GC1")then return true end
 action=integer(action)base=integer(base,10000000000)
 if not action or not base or not validKey(enemy)or room~=tostring(CurrentRoomName())then return true end
 local state=Buddy.GunCriticalState()local id=action.."/"..enemy
 if state.done[id]then NetSend("GCA "..action.." "..room.." "..enemy)return true end
 if state.failed[id]then NetSend("GCN "..action.." "..room.." "..enemy)return true end
 local previous=state.requests[id]
 if previous then
  if previous.critical~=(crit=="1")or previous.base~=base then NetLog("gun-critical: contradictory received hit "..action)else Buddy.TryGunCriticalRequest(state,id,previous)end
  return true
 end
 if #state.requestOrder>=128 then local oldest=table.remove(state.requestOrder,1)state.requests[oldest]=nil state.done[oldest]=nil state.failed[oldest]=nil end
 state.requestOrder[#state.requestOrder+1]=id
 state.requests[id]={action=action,enemy=enemy,critical=crit=="1",base=base,at=_worldTime or 0,askedAt=-math.huge}
 Buddy.TryGunCriticalRequest(state,id,state.requests[id])
 return true
end
function Buddy.PumpGunCritical()
 if not Buddy.HasPeerFeature("GC1")then
  if Buddy.gunCritical then Buddy.GunCriticalState()end
  return
 end
 local state=Buddy.GunCriticalState()local now=_worldTime or 0 local history=Buddy.OutgoingActions()
 for i=#state.sourcePending,1,-1 do
  local event=state.sourcePending[i]
  if now-event.at>20 or queueSource(Buddy.actionByVolley[event.weapon.."/"..event.volley],event,state)then table.remove(state.sourcePending,i)end
 end
 for _,record in pairs(history)do
  for _,entry in pairs(record.gunCriticalPackets or{})do
   if entry.epoch==state.key and not entry.acked and not entry.failed and now-entry.at<=20 and now-entry.sentAt>=.1 then NetSend(entry.packet)entry.sentAt=now end
  end
 end
 local actions=Buddy.IncomingActions()
 for id,event in pairs(state.requests)do
  if now-event.at>20 then state.requests[id]=nil NetLog("gun-critical: canonical metadata timed out "..event.action)
  else
   Buddy.TryGunCriticalRequest(state,id,event)
   if state.requests[id]and now-event.askedAt>=.1 then
    if not actions.seen[event.action]then NetSend("AF "..event.action.." "..state.room)end
    NetSend("GCF "..event.action.." "..state.room.." "..event.enemy)event.askedAt=now
   end
  end
 end
end
end

function Buddy.ProjectileIdentity(weapon,volley,index,name)
    return weapon.."/"..volley.."/"..index.."/"..name
end

function Buddy.ProjectileImpactAllowed(weapon,name,index)
    if weapon=="RangedWeapon" and name=="ArtemisProjectile" then
        return index==0 and Buddy.HasPeerFeature("AC1")
    end
    if weapon~=name then return false end
    if weapon=="GunWeapon" then return true end
    if index~=0 then return false end
    if weapon=="ArtemisLegendary" then return Buddy.HasPeerFeature("PF1") end
    if weapon=="RangedWeapon" then return Buddy.HasPeerFeature("CF1") end
    return false
end

function Buddy.ProjectileCriticalAllowed(weapon,name,index)
    if index~=0 then return false end
    if weapon=="GunWeapon" and name=="GunWeapon" then return Buddy.HasPeerFeature("GC1") end
    return weapon=="RangedWeapon" and name=="ArtemisProjectile" and Buddy.HasPeerFeature("AC1")
end

function Buddy.ProjectileDied(t)
    if not t or not t.WeaponName or not t.name or type(t.ProjectileVolley)~="number"
        or type(t.FireIndex)~="number" then return end
    local hero=MyHero()
    local peer=CurrentRun and rawget(CurrentRun,"Hero2")
    -- OnProjectileDeath's triggeredById/TriggeredByTable identify the hit
    -- target. The projectile owner is AttackerTable, including on ricochets.
    local owner=t.AttackerTable and t.AttackerTable.ObjectId
    if hero and owner==hero.ObjectId then
        Buddy.OutgoingActions()
        local event={weapon=t.WeaponName,volley=t.ProjectileVolley,index=t.FireIndex,
            name=t.name,last=t.LastProjectileDeath}
        if t.UnitsHit==1 and NetProjectileDeathImpact
            and Buddy.ProjectileImpactAllowed(t.WeaponName,t.name,t.FireIndex) then
            local target,x,y=NetProjectileDeathImpact(owner,t.WeaponName,t.ProjectileVolley,t.FireIndex,t.name)
            local key=target and enemyKey[target]
            if key and target==t.triggeredById then event.hit={key=key,x=x,y=y} end
        end
        Buddy.outProjectileDeaths[#Buddy.outProjectileDeaths+1]=event
    elseif peer and owner==peer.ObjectId then
        local state=Buddy.IncomingActions()
        local key=Buddy.ProjectileIdentity(t.WeaponName,t.ProjectileVolley,t.FireIndex,t.name)
        state.nativeDeaths[key]=(state.nativeDeaths[key] or 0)+1
    end
end

function Buddy.OnProjectileLifecycle(text)
    local ack,ackRoom=string.match(text,"^PK (%d+) (%S+)$")
    if ack then
        Buddy.OutgoingActions()
        local record=Buddy.projectileHistory[tonumber(ack)]
        if record and record.room==ackRoom and ackRoom==tostring(CurrentRoomName()) then
            Buddy.projectileHistory[tonumber(ack)]=nil
        end
        return true
    end
    -- The reliable impact also carries its decision. The earlier GC message
    -- remains useful when the copy hits naturally before this packet arrives.
    local critical,base
    if string.match(text,"^PL3 ") then
        local impact,flag,units=string.match(text,"^PL3 (.+) ([01]) (%d+)$")
        base=tonumber(units)
        if not impact or not base or base<1 or base>10000000000 or not Buddy.HasPeerFeature("GC1") then return true end
        critical=flag=="1"
        text="PL2 "..impact
    end
    local serial,room,action,weapon,name,index,target,x,y=string.match(text,
        "^PL2 (%d+) (%S+) (%d+) (%S+) (%S+) (%d+) (%S+) (-?%d+) (-?%d+)$")
    if serial then
        x,y=tonumber(x),tonumber(y)
        if not Buddy.ProjectileImpactAllowed(weapon,name,tonumber(index))
            or (critical~=nil and not Buddy.ProjectileCriticalAllowed(weapon,name,tonumber(index)))
            or math.abs(x)>100000000000 or math.abs(y)>100000000000 then return true end
    else
        serial,room,action,weapon,name,index=string.match(text,"^PL (%d+) (%S+) (%d+) (%S+) (%S+) (%d+)$")
    end
    if not serial then return critical~=nil end
    if room~=tostring(CurrentRoomName()) then return true end
    serial,action,index=tonumber(serial),tonumber(action),tonumber(index)
    local state=Buddy.IncomingActions()
    if state.projectileDone[serial] then
        NetSend("PK "..serial.." "..room)
    elseif not state.projectileSeen[serial] then
        state.projectileSeen[serial]=true
        local event={serial=serial,room=room,
            action=action,weapon=weapon,name=name,index=index,at=_worldTime or 0,
            hit=target and {key=target,x=x/1000,y=y/1000,critical=critical,base=base} or nil}
        state.projectilePending[#state.projectilePending+1]=event
        -- Apply immediately if the copy fired. A natural impact can occur
        -- before the next lifecycle pump even though PL3 is already received.
        if critical~=nil then Buddy.ProvideGunCriticalForImpact(event) end
    end
    return true
end

function Buddy.PumpProjectileLifecycle()
    Buddy.OutgoingActions()
    local now=_worldTime or 0
    local deaths=Buddy.outProjectileDeaths
    Buddy.outProjectileDeaths={}
    for _,event in ipairs(deaths) do
        local key=event.weapon.."/"..event.volley
        local action=Buddy.actionByVolley[key]
        if action then
            Buddy.projectileSerial=(Buddy.projectileSerial or 0)+1
            local serial=Buddy.projectileSerial
            local room=tostring(CurrentRoomName())
            local packet=string.format("PL %d %s %d %s %s %d",serial,room,action.serial,event.weapon,event.name,event.index)
            if event.weapon=="ShieldThrow"and event.name=="ShieldThrow"and event.index==0 and action.returnObserved and Buddy.HasPeerFeature("SR1")then
                packet=string.format("PLR %d %s %d ShieldThrow ShieldThrow 0",serial,room,action.serial)
            elseif event.hit and Buddy.HasPeerFeature("PL2")
                and Buddy.ProjectileImpactAllowed(event.weapon,event.name,event.index) then
                packet=string.format("PL2 %d %s %d %s %s %d %s %d %d",serial,room,action.serial,
                    event.weapon,event.name,event.index,event.hit.key,math.floor(event.hit.x*1000+0.5),math.floor(event.hit.y*1000+0.5))
                local decision=Buddy.GunCriticalForImpact and Buddy.GunCriticalForImpact(action,event)
                if decision then packet="PL3"..string.sub(packet,4)..string.format(" %d %d",decision.critical and 1 or 0,decision.base) end
            end
            Buddy.projectileHistory[serial]={packet=packet,room=room,sentAt=now,at=now}
            NetSend(packet)
            Buddy.projectileSent=(Buddy.projectileSent or 0)+1
            if event.last then Buddy.actionByVolley[key]=nil end
        end
    end
    for serial,event in pairs(Buddy.projectileHistory) do
        if now-event.at>20 then
            Buddy.projectileHistory[serial]=nil
            NetLog("projectiles: completion acknowledgement timed out "..serial)
        elseif now-event.sentAt>=0.1 then
            NetSend(event.packet)
            event.sentAt=now
        end
    end
    local state=Buddy.IncomingActions()
    local pending=state.projectilePending
    state.projectilePending={}
    local peer=CurrentRun and rawget(CurrentRun,"Hero2")
    for _,event in ipairs(pending) do
        local volley=state.volleys[event.action]
        local completed=false
        if state.done[event.action] and type(volley)=="number" and peer and IsPlaced(peer.ObjectId) then
            local key=Buddy.ProjectileIdentity(event.weapon,volley,event.index,event.name)
            local consumed=state.consumedDeaths[key] or 0
            if (state.nativeDeaths[key] or 0)>consumed then
                completed=true
            elseif not Buddy.ShieldReturnCompletionReady(event.action,event.room)then
                -- Negotiated source owner-return must play before completion.
            elseif NetEndReplayProjectile then
                if event.hit and not event.impactRequested and NetReplayProjectileImpact then
                    -- Native identity/owner guards and the projectile's hit list
                    -- prevent repeated collision effects. HP remains authoritative.
                    local target=enemyByKey[event.hit.key]
                    if event.hit.critical~=nil and target then Buddy.ProvideGunCriticalForImpact(event) end
                    local result=target and NetReplayProjectileImpact(peer.ObjectId,event.weapon,volley,event.index,
                        event.name,target.ObjectId,event.hit.x,event.hit.y) or -2
                    event.impactRequested=true
                    if result~=1 and result~=2 then
                        NetLog("projectiles: impact unavailable "..event.weapon.."/"..event.action.." ("..tostring(result)..")")
                    end
                end
                local result=NetEndReplayProjectile(peer.ObjectId,event.weapon,volley,event.index,event.name)
                -- The native manager removes it on its own next update.
                -- Only its OnProjectileDeath callback acknowledges completion.
                if result==1 then event.nativeRequested=true end
            end
            if completed then state.consumedDeaths[key]=consumed+1 end
        elseif not state.seen[event.action] and now-(event.askedAt or -99)>=0.1 then
            NetSend("AF "..event.action.." "..event.room)
            event.askedAt=now
        end
        if completed then
            state.projectileDone[event.serial]=true
            NetSend("PK "..event.serial.." "..event.room)
            Buddy.projectilePlayed=(Buddy.projectilePlayed or 0)+1
        elseif now-event.at<=20 then
            state.projectilePending[#state.projectilePending+1]=event
        else
            NetLog("projectiles: native completion not resolved "..event.weapon.."/"..event.action)
        end
    end
end

function Buddy.OnVisual(text)
    local serial, room, action, key, name, payload = string.match(text, "^VX (%d+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
    if serial == nil then return false end
    if room ~= tostring(CurrentRoomName()) then return true end
    Buddy.visualSeen = Buddy.visualSeen or {}
    local event = room .. "/" .. serial
    if Buddy.visualSeen[event] then return true end
    Buddy.visualSeen[event] = true
    Buddy.visualQueue = Buddy.visualQueue or {}
    Buddy.visualQueue[#Buddy.visualQueue+1] = {serial=tonumber(serial),room=room, action=action, key=key, name=name, payload=payload,at=_worldTime or 0}
    return true
end

function Buddy.PumpVisuals()
Buddy.ClearHitFx(false)
    Buddy.RetryActions()
    Buddy.PumpShieldReturns()
    Buddy.PumpGunCritical()
    Buddy.FlushWeaponMethods()
    Buddy.PumpProjectileLifecycle()
    if Buddy.visualRoom ~= CurrentRoomName() then
        Buddy.visualRoom, Buddy.visualTargets, Buddy.visualLast = CurrentRoomName(), {}, {}
    end
    Buddy.visualLast = Buddy.visualLast or {}
    local queue = Buddy.visualQueue or {}
    Buddy.visualQueue = {}
    for _, event in ipairs(queue) do
        if event.room == tostring(CurrentRoomName()) then
            local args = Buddy.UnpackArgs(event.payload)
            local peer = CurrentRun and rawget(CurrentRun,"Hero2")
            local unit = event.key == "@" and peer or enemyByKey[event.key]
            local managedWarning = unit and event.name==unit.FuseWarningAnimation
                and (unit.CoopFuseWarningManaged or (Role()=="client" and Buddy.fuseAuthority and unit.FuseDuration~=nil))
            local id = unit and unit.ObjectId
            if string.sub(event.key,1,1) == "~" then
                local target = Buddy.visualTargets[event.key]
                if target == nil and event.action == "C" and args.CoopX and args.CoopY then
                    target = SpawnObstacle({Name="InvisibleTarget", Group="Scripting", LocationX=args.CoopX, LocationY=args.CoopY})
                    Buddy.visualTargets[event.key] = target
                end
                if target and event.action == "C" and args.CoopX and args.CoopY then
                    local at = GetLocation({Id=target})
                    if at then Teleport({Id=target,DestinationId=target,OffsetX=args.CoopX-at.X,OffsetY=args.CoopY-at.Y}) end
                end
                id = target
            end
id=Buddy.HitAnchor(event,args,id)
            args.CoopX, args.CoopY = nil,nil
            local order = event.key .. "/" .. event.name
            local last = Buddy.visualLast[order] or -1
            if event.action=="M" and not Buddy.NativeMethodReady(args,event) then
                if (_worldTime or 0)-event.at<20 then Buddy.visualQueue[#Buddy.visualQueue+1]=event
                else NetLog("visuals: native weapon action not completed for method "..tostring(event.name)) end
            elseif managedWarning then
                -- Repeated authoritative fuse state owns this warning's
                -- lifetime; a late one-shot VX must not duplicate/stop it.
            elseif event.serial < last then
                -- A late creation cannot resurrect a warning already stopped.
            elseif id and IsPlaced(id) then
                Buddy.visualLast[order] = event.serial
                args.Name, args.DestinationId, args.CoopNetEcho = event.name,id,true
                if event.action == "C" then CreateAnimation(args)
                elseif event.action == "S" then StopAnimation(args)
                elseif event.action == "A" then args.Name=nil args.Id=id SetAlpha(args)
                elseif event.action == "F" then args.Name=nil args.Id=id Flash(args)
                elseif event.action == "H" then args.Name=args.CoopSound args.CoopSound=nil args.Id=id PlaySound(args)
                elseif event.action == "M" then
                    args.Id,args.Weapon=id,args.CoopWeapon args.CoopWeapon=nil args.Name=nil args.CoopAfterAction=nil
                    RunWeaponMethod(args)
                end
                NetLog("visuals: "..event.action.." "..event.name.." target="..event.key)
            elseif event.action == "S" then
                Buddy.visualLast[order] = event.serial
elseif (_worldTime or 0)-event.at < (event.name=="HitSparkEnemyDamaged" and 0.3 or 20) then
                Buddy.visualQueue[#Buddy.visualQueue+1] = event
            end
        end
    end
end

function Buddy.OnClearEffect(text)
    local serial, room, key, effect = string.match(text, "^EC (%d+) (%S+) (%S+) (%S+)$")
    if serial == nil then return false end
    Buddy.clearSeen = Buddy.clearSeen or {}
    if Buddy.clearSeen[serial] then return true end
    Buddy.clearSeen[serial] = true
    if room == tostring(CurrentRoomName()) then
        Buddy.effectQueue[#Buddy.effectQueue + 1] = { key = key, effect = effect, clear = true,room=room,at=_worldTime or 0 }
    end
    return true
end

function Buddy.InstallVisualRelay()
    if Buddy.visualHooked or CreateAnimation == nil or StopAnimation == nil then return end
    Buddy.visualHooked = true
    local function wrap(real, action)
        return function(args)
            if args and not args.CoopNetEcho then
                local foreign = Buddy.ForeignHeroEvent()
                local hero = MyHero()
                local caller = debug.getinfo(2, "S")
                local src = caller and caller.source or ""
                local power = string.find(src, "Powers.lua", 1, true) or string.find(src, "TraitScripts.lua", 1, true)
                    or string.find(src, "ShoutScripts.lua", 1, true) or string.find(src, "AssistScripts.lua", 1, true)
                local world = Role()=="host" and (string.find(src,"EnemyAI.lua",1,true)
                    or string.find(src,"CombatPresentation.lua",1,true) or string.find(src,"Combat.lua",1,true))
                local destinations = args.DestinationIds or { args.DestinationId }
                local names = args.Names or (type(args.Name)=="table" and args.Name or { args.Name })
                for _, destination in ipairs(destinations) do
                    local isHero = hero and destination==hero.ObjectId or destination==Buddy.Id
                    local key = not foreign and hero and destination == hero.ObjectId and "@" or nil
                    local keyedWorld = Role()=="host" and enemyKey[destination]~=nil
                    if key == nil and not isHero and (keyedWorld or world or (power and not foreign)) and type(destination)=="number" then
                        key = enemyKey[destination]
                        -- AI warning anchors are world obstacles in the same ID range
                        -- as screen components. The caller, not that numeric range,
                        -- establishes that they belong to the world.
                        if key == nil and (destination < 2000000 or string.find(src,"EnemyAI.lua",1,true))
                            and IsPlaced(destination) then key = "~"..destination end
                    end
                    if key then
                        local sent = {}
                        for k,v in pairs(args) do sent[k]=v end
                        sent.Names, sent.DestinationIds = nil, nil
if string.sub(key,1,1)=="~" or (action=="C" and key~="@" and args.Name=="HitSparkEnemyDamaged") then
                            local at=GetLocation({Id=destination})
                            if at then sent.CoopX,sent.CoopY=at.X,at.Y end
                        end
                        local payload = Buddy.PackArgs(sent)
                        for _, name in ipairs(names) do
                            if type(name)=="string" and not string.find(name,"%s") then
                                Buddy.visualSerial=(Buddy.visualSerial or 0)+1
                                NetSend("VX "..Buddy.visualSerial.." "..tostring(CurrentRoomName()).." "
                                    ..action.." "..key.." "..name.." "..payload)
                            else
                                CoopNetDiagnostic("visual-name-type", {operation=action,target=destination,args=args})
                            end
                        end
                    end
                end
            end
            return real(args)
        end
    end
    CreateAnimation = wrap(CreateAnimation, "C")
    StopAnimation = wrap(StopAnimation, "S")
    -- These native presentations also originate in Lua (perfect dash,
    -- invisibility). Relay by owner, using the same ordered visual queue.
    local function presentation(real, action)
        return function(args)
            local hero=MyHero()
            if args and hero and args.Id==hero.ObjectId and not args.CoopNetEcho
                and not Buddy.mirrorFire and not Buddy.ForeignHeroEvent() then
                local copy=ShallowCopyTable(args)
                copy.CoopSound=args.Name
                Buddy.visualSerial=(Buddy.visualSerial or 0)+1
                NetSend("VX "..Buddy.visualSerial.." "..tostring(CurrentRoomName()).." "..action
                    .." @ "..action.." "..Buddy.PackArgs(copy))
            end
            return real(args)
        end
    end
    if SwapWeapon then
        local realSwap=SwapWeapon
        SwapWeapon=function(args)
            local hero=MyHero()
            if args and hero and args.DestinationId==hero.ObjectId and Buddy.ForeignHeroEvent() then return end
            return realSwap(args)
        end
    end
    if SetAlpha then SetAlpha=presentation(SetAlpha,"A") end
    if Flash then Flash=presentation(Flash,"F") end
    if PlaySound then PlaySound=presentation(PlaySound,"H") end
    if RunWeaponMethod then
        local realMethod=RunWeaponMethod
        RunWeaponMethod=function(args)
            local hero=MyHero()
            if args and hero and args.Id==hero.ObjectId and not args.CoopNetEcho
                and Buddy.ForeignHeroEvent() then return end
            if args and hero and args.Id==hero.ObjectId and args.Method=="RecallProjectiles"
                and type(args.Weapon)=="string" and not args.CoopNetEcho and not Buddy.mirrorFire
                and not Buddy.ForeignHeroEvent() then
                local copy=ShallowCopyTable(args) copy.CoopWeapon=args.Weapon
                -- Capture existing volleys before another native shot can fire.
                Buddy.QueueWeaponMethod(copy)
            end
            return realMethod(args)
        end
    end
    local function propertyWrap(real, kind)
        return function(args)
            local hero = MyHero()
            if args and hero and args.DestinationId==hero.ObjectId and not args.CoopNetEcho
                and Buddy.ForeignHeroEvent() then return end
            local caller = debug.getinfo(2, "f")
            if args ~= nil and hero ~= nil and args.DestinationId == hero.ObjectId
                and (caller == nil or (caller.func ~= ApplyWeaponPropertyChange and caller.func ~= ApplyUnitPropertyChange))
                and (args.WeaponName ~= nil or kind == "U" or kind == "T") and not args.CoopNetEcho and not Buddy.mirrorFire
                and args.Property ~= "ShowFreeAimLine" and args.Property ~= "AimLineAnimation"
                and args.Property ~= "ShowAimLine" then
                Buddy.propertySerial = (Buddy.propertySerial or 0) + 1
                local sent = {}
                for k, v in pairs(args) do sent[k] = v end
                if args.Property == "OverrideFireRequestTarget" and args.Value ~= -1 then
                    sent.TargetKey = args.Value == hero.ObjectId and "@" or enemyKey[args.Value]
                    if sent.TargetKey == nil then return real(args) end
                end
                NetSend("BU " .. Buddy.propertySerial .. " " .. tostring(CurrentRoomName())
                    .. " " .. kind .. " " .. Buddy.PackArgs(sent))
            end
            local result=table.pack(real(args))
            Buddy.NativeStateChanged(args,kind)
            return table.unpack(result,1,result.n)
        end
    end
    for _,name in ipairs({"EquipWeapon","UnequipWeapon"}) do
        local original=_G[name]
        if type(original)=="function" then
            _G[name]=function(args,...)
                local result=table.pack(original(args,...))
                Buddy.NativeStateChanged(args)
                return table.unpack(result,1,result.n)
            end
        end
    end
    SetWeaponProperty = propertyWrap(SetWeaponProperty, "W")
    SetProjectileProperty = propertyWrap(SetProjectileProperty, "P")
    SetEffectProperty = propertyWrap(SetEffectProperty, "E")
    SetUnitProperty = propertyWrap(SetUnitProperty, "U")
    SetThingProperty = propertyWrap(SetThingProperty, "T")
    local realEffect = ApplyEffectFromWeapon
    ApplyEffectFromWeapon = function(args)
        local hero = MyHero()
        if args ~= nil and hero ~= nil and args.Id == hero.ObjectId and not args.CoopNetEcho
            and args.EffectName ~= nil and args.WeaponName ~= nil then
            local key = args.DestinationId == hero.ObjectId and "@" or enemyKey[args.DestinationId]
            -- EFFECT_CHANNEL_SINGLE: explicit effects owned by either player
            -- use the ordered E3 path; the native callback consumes this echo.
            if key ~= nil then
                Buddy.effectEcho[tostring(args.DestinationId) .. "/" .. args.EffectName] = (_worldTime or 0) + 0.5
                Buddy.TellEffect(key,args.EffectName,args.WeaponName)
            end
        end
        return realEffect(args)
    end
    local realClear = ClearEffect
    ClearEffect = function(args)
        local hero = MyHero()
        local key = hero ~= nil and args ~= nil and args.Id == hero.ObjectId and "@" or nil
        -- A mapped enemy is a shared status target regardless of which game
        -- script clears it. Echo-marked replay remains local to this copy.
        if key == nil and args ~= nil then key = enemyKey[args.Id] end
        if key ~= nil and not args.CoopNetEcho then
            for _,name in ipairs(args.Names or (type(args.Name)=="table" and args.Name or {args.Name})) do
                if type(name)=="string" then
                    Buddy.TellEffect(key,name,nil,true)
                end
            end
        end
        return realClear(args)
    end
    if not Buddy.selfEffectHooked and OnEffectApply ~= nil then
        Buddy.selfEffectHooked = true
        OnEffectApply({ function(args)
            local hero = MyHero()
            local victim = args ~= nil and args.TriggeredByTable or nil
            if hero == nil or victim == nil or victim.ObjectId ~= hero.ObjectId then return end
            local effect = args.EffectName
            local weapon = effect ~= nil and Buddy.MyBoonEffects ~= nil and Buddy.MyBoonEffects[effect] or nil
            if weapon == nil then return end
            local echo = tostring(hero.ObjectId) .. "/" .. effect
            if Buddy.effectEcho[echo] ~= nil and (_worldTime or 0) <= Buddy.effectEcho[echo] then
                Buddy.effectEcho[echo] = nil
                return
            end
            Buddy.TellEffect("@",effect,weapon)
        end })
    end
    NetLog("visuals: hero passive animation and explicit effect relay installed")
end

-- Verified presentation strings and two RangedWeapon motion fields. Never
-- infer enum names, damage or ammunition from a numeric reflection result.
function Buddy.IsOwnedAmmoSlow(hero,weapon)
    local own=MyHero()
    return weapon=="StoredAmmoSlowApplicator" and hero and own and hero.ObjectId==own.ObjectId
        and type(GetNumMetaUpgrades)=="function" and GetNumMetaUpgrades("StoredAmmoSlowMetaUpgrade")>0
end

function Buddy.IsAmmoSlowPair(weapon,effect)
    return weapon=="StoredAmmoSlowApplicator" and (effect=="StoredAmmoSlow" or effect=="StoredAmmoSlowReduceDamageOutput")
end

function Buddy.IsAmmoMetaProperty(args,kind)
    return kind=="E" and Buddy.IsAmmoSlowPair(args.WeaponName or args.Weapon,args.EffectName)
        and (args.Property=="Modifier" or args.Property=="Active")
end

function Buddy.AppendAmmoMetaEffects(hero,records,effects)
    if not Buddy.IsOwnedAmmoSlow(hero,"StoredAmmoSlowApplicator") or type(NetGetAmmoSlowData)~="function" then return end
    local rank=GetNumMetaUpgrades("StoredAmmoSlowMetaUpgrade") local epoch=Buddy.nativeStateEpoch or 0
    local room=CurrentRun and CurrentRun.CurrentRoom local state=Buddy.ammoMetaDefinitions
    if not state or state.hero~=hero or state.id~=hero.ObjectId or state.room~=room or state.rank~=rank or state.epoch~=epoch then
        local ok,slow,slowActive,damage,damageActive=pcall(NetGetAmmoSlowData,hero.ObjectId)
        if not ok then return end
        for _,value in ipairs({{slow,slowActive},{damage,damageActive}}) do
            if type(value[1])~="number" or value[1]~=value[1] or math.abs(value[1])>1024 or type(value[2])~="boolean" then return end
        end
        state={hero=hero,id=hero.ObjectId,room=room,rank=rank,epoch=epoch,records={},effects={}}
        for _,field in ipairs({{"StoredAmmoSlow",slow,slowActive},{"StoredAmmoSlowReduceDamageOutput",damage,damageActive}}) do
            local effect,modifier,active=field[1],field[2],field[3]
            local encoded=Buddy.BoonValue(modifier)
            if not encoded then return end
            state.records[#state.records+1]="E|NativeAmmoMeta|"..effect.."|Modifier|"..encoded.."|Absolute|StoredAmmoSlowApplicator"
            state.records[#state.records+1]="E|NativeAmmoMeta|"..effect.."|Active|"..Buddy.BoonValue(active).."|Absolute|StoredAmmoSlowApplicator"
            if active then state.effects[effect]="StoredAmmoSlowApplicator" end
        end
        Buddy.ammoMetaDefinitions=state
    end
    for _,record in ipairs(state.records) do records[#records+1]=record end
    for effect,weapon in pairs(state.effects) do effects[effect]=weapon end
end

function Buddy.NativeStateType(kind,target,prop,weapon)
    if target~="-" then return nil end
    if (kind=="P" and prop=="StartFx2") or (kind=="W" and (prop=="ChargeStartAnimation" or prop=="FireFx")) then return "string" end
    if kind=="W" and weapon=="RangedWeapon" and (prop=="SelfVelocity" or prop=="SpeedMultiplier") then return "number" end
end

function Buddy.NativeStateWatch(hero)
    local state=Buddy.nativeStateWatch
    if not state or state.hero~=hero then state={hero=hero,fields={}} Buddy.nativeStateWatch=state end
    return state
end

function Buddy.WatchNativeState(state,kind,target,prop,weapons,trait,value)
    for _,weapon in ipairs(weapons) do
        local expected=Buddy.NativeStateType(kind,target,prop,weapon)
        if expected and type(value)==expected then
            local key=kind.."/"..weapon.."/"..prop
            local field=state.fields[key]
            if not field then field={kind=kind,weapon=weapon,prop=prop,expected=expected,assets={}} state.fields[key]=field state.recipe=nil end
            if expected=="string" then
                local assets=field.assets[value] or {} field.assets[value]=assets
                local function add(list)
                    for _,name in pairs(list or {}) do
                        if type(name)=="string" and name~="" and not assets[name] then assets[name]=true state.recipe=nil end
                    end
                end
                for _,key in ipairs({"Binks","WeaponBinks","LoadBinks"}) do add(trait[key]) end
                local override=trait.WeaponDataOverride and trait.WeaponDataOverride[weapon]
                if override then add(override.Binks) add(override.WeaponBinks) end
            end
        end
    end
end

function Buddy.NativeStateRecords(hero,melee,kit,recipe)
    local state=Buddy.NativeStateWatch(hero)
    local room=CurrentRun and CurrentRun.CurrentRoom local epoch=Buddy.nativeStateEpoch or 0
    if state.recipe==recipe and state.room==room and state.id==hero.ObjectId and state.melee==melee and state.epoch==epoch then return state.records end
    local keys={} for key in pairs(state.fields) do keys[#keys+1]=key end table.sort(keys)
    local records,assets={},{}
    for _,key in ipairs(keys) do
        local field=state.fields[key]
        if kit[field.weapon] then
            local getter
            if field.kind=="P" then getter=GetProjectileProperty else getter=GetWeaponDataValue end
            if type(getter)=="function" then
                local ok,value=pcall(getter,{Id=hero.ObjectId,WeaponName=field.weapon,Property=field.prop})
                local encoded=ok and type(value)==field.expected and Buddy.BoonValue(value)
                if encoded then
                    records[#records+1]=table.concat({field.kind,"NativeState","-",field.prop,encoded,"Absolute",field.weapon},"|")
                    if field.expected=="string" then for name in pairs(field.assets[value] or {}) do assets[name]=true end end
                end
            end
        end
    end
    local names={} for name in pairs(assets) do names[#names+1]=name end table.sort(names)
    for _,name in ipairs(names) do records[#records+1]="R|"..Buddy.BoonValue(name) end
    state.recipe,state.room,state.id,state.melee,state.epoch,state.records=recipe,room,hero.ObjectId,melee,epoch,records
    return records
end

function Buddy.NativeStateChanged(args,kind)
    local hero=MyHero()
    if not args or not hero or args.CoopNetEcho or Buddy.mirrorFire or Buddy.ForeignHeroEvent()
        or (args.DestinationId or args.Id)~=hero.ObjectId then return end
    local weapon=args.WeaponName or args.Weapon
    if kind==nil or Buddy.IsAmmoMetaProperty(args,kind) or Buddy.NativeStateType(kind,"-",args.Property,weapon) or (kind=="W" and args.Property=="Projectile")
        or (kind=="W" and not weapon and (args.Property=="SelfVelocity" or args.Property=="SpeedMultiplier")) then
        Buddy.nativeStateEpoch=(Buddy.nativeStateEpoch or 0)+1
    end
end

function Buddy.BoonRecords(hero, melee)
    local kit = Buddy.BoonKit(melee, hero)
    local nativeState=Buddy.NativeStateWatch(hero)
    local ownedTraits = {}
    for _, trait in pairs(hero.Traits or {}) do ownedTraits[trait.Name] = true end
    local records = Buddy.AssetRecords(hero,melee)
    local dependentPresentation = {}
    -- Эффекты, которые мои дары включают на моём оружии: их наложение на врага
    -- уезжает соседу (`Buddy.InstallEffectRelay`).
    local effects = {}

    for i, trait in pairs(hero.Traits or {}) do
        for _, change in pairs(trait.PropertyChanges or {}) do
            local value = Buddy.BoonValue(change.ChangeValue)
            -- Три вида: эффект (`E`), и - для вида - свойства снаряда (`P`) и
            -- оружия (`W`): стрелы Ареса красные (`ProjectileProperty Graphic =
            -- BowWeaponArrow-Ares`), натяжение светится (`MinChargeStartFx`).
            -- Transfer processed properties actually applied by owned traits.
            -- Mirror damage is still suppressed; geometry/lifetime/cast buffs
            -- must match the owner as well as colors.
            local kind, target, prop = nil, "-", nil
            if change.EffectName ~= nil and change.EffectProperty ~= nil then
                kind, target, prop = "E", change.EffectName, change.EffectProperty
            elseif change.ProjectileProperty ~= nil then
                kind, target, prop = "P", change.ProjectileName or (change.ExcludeProjectileName ~= nil and ("!" .. change.ExcludeProjectileName) or "-"), change.ProjectileProperty
            elseif change.WeaponProperty ~= nil then
                kind, prop = "W", change.WeaponProperty
            elseif change.UnitProperty ~= nil then
                kind, prop = "U", change.UnitProperty
            elseif change.ThingProperty ~= nil then
                kind, prop = "T", change.ThingProperty
            end

            if kind ~= nil and value ~= nil and prop ~= "AimLineAnimation" and prop ~= "ShowFreeAimLine"
                and (change.TraitName == nil or ownedTraits[change.TraitName]) then
                local names, path = {}, {}
                local function include(w)
                    if w == nil or path[w] then return end
                    -- Match ApplyWeaponPropertyChange: illegal roots return
                    -- before linked recursion. Different valid paths remain
                    -- different applications (e.g. primary -> dash plus dash).
                    if (change.LegalWeapons and not Contains(change.LegalWeapons,w))
                        or (change.LegalWeapon and change.LegalWeapon~=w)
                        or (change.LegalUnits and not Contains(change.LegalUnits,hero.Name)) then return end
                    path[w] = true
                    if kit[w] then names[#names + 1] = w end
                    if not change.ExcludeLinked then
                        for _, linked in pairs(WeaponSets.LinkedWeaponUpgrades[w] or {}) do include(linked) end
                    end
                    path[w] = nil
                end
                -- The game applies both fields independently when both exist.
                include(change.WeaponName)
                for _, w in pairs(change.WeaponNames or {}) do include(w) end
                if (kind == "U" or kind == "T") and (change.LegalUnits == nil or Contains(change.LegalUnits, hero.Name)) then
                    names = { "-" }
                end
                table.sort(names)
                if #names > 0 and kind == "E" and prop == "Active" and change.ChangeValue == true then
                    effects[target] = effects[target] or names[1]
                end
                if #names > 0 then
                    Buddy.WatchNativeState(nativeState,kind,target,prop,names,trait,change.ChangeValue)
                    local record = table.concat({ kind, tostring(trait.Name) .. "#" .. tostring(i),
                        target, prop, value, tostring(change.ChangeType or "Absolute"),
                        table.concat(names, ",") }, "|")
                    -- Stock ApplyLinkedTraitPropertyChanges reapplies the
                    -- existing god's conditional appearance after a new aspect.
                    -- Keep those absolute visual overrides after base graphics,
                    -- exactly once. Numeric and effect application order stays.
                    if change.TraitName and kind == "P" and type(change.ChangeValue) == "string"
                        and (change.ChangeType or "Absolute") == "Absolute"
                        and (prop == "Graphic" or prop == "AttachedAnim" or prop == "DissipateGraphic") then
                        dependentPresentation[#dependentPresentation + 1] = record
                    else records[#records + 1] = record end
                end
            end
        end
    end

    for _, record in ipairs(dependentPresentation) do records[#records + 1] = record end

    -- Обычное оглушение от удара - свойство самого оружия, не дара. Врагом
    -- правит ИИ хозяина, и без пересылки удары второй его атаки не сбивали:
    -- замерено 28.09, снимки D5 - `OnHitStun` только у владельца (13 и 17).
    -- От зеркала оно ложится тем же вызовом (опыт 11:34: `stun=1` и от
    -- зеркала, и от своего героя).
    Buddy.AppendAmmoMetaEffects(hero,records,effects)
    effects.OnHitStun = effects.OnHitStun or melee
    effects.OnHitStunPerfectCharge = effects.OnHitStunPerfectCharge or melee

    local recipe=table.concat(records,";")
    for _,record in ipairs(Buddy.NativeStateRecords(hero,melee,kit,recipe)) do records[#records+1]=record end
    return table.concat(records, ";"), effects, #records
end

function Buddy.SendBoons()
    local hero = MyHero()
    local melee = Buddy.MyWeapon()
    if hero == nil or melee == nil then
        return
    end

    local payload, effects, count = Buddy.BoonRecords(hero, melee)
    Buddy.MyBoonEffects = effects
    Buddy.SendWorldTraits(hero)
    local now = _worldTime or 0
    local at = Buddy.SentBoonsAt or 0
    local signature = melee .. "|" .. payload
    if signature == Buddy.SentBoonSignature and now >= at and now - at < Buddy.BOONS_EVERY then
        return
    end

    if payload ~= Buddy.SentBoons then
        NetLog("boons: my weapon effects for the partner's mirror - " .. count .. " (" .. string.sub(payload, 1, 300) .. ")")
    end

    Buddy.SetFriendlyProjectiles(hero)
    if signature ~= Buddy.SentBoonSignature then
        Buddy.boonVersion = (Buddy.boonVersion or 0) + 1
        Buddy.boonSnapshots = Buddy.boonSnapshots or {}
        Buddy.boonSnapshots[Buddy.boonVersion] = payload
        Buddy.boonSnapshots[Buddy.boonVersion-32] = nil
        Buddy.SentBoonSignature = signature
    end
    Buddy.SentBoons = payload
    Buddy.SentBoonsAt = now
    -- Метка `EF`, а не одна буква `I`: пакет с первым байтом `I` DLL считает
    -- пакетом геймпада (`input.cpp:1075`) и до Lua он не доходит.
    NetSend("EF " .. Buddy.boonVersion .. " " .. tostring(CurrentRoomName()) .. " " .. (payload == "" and "-" or payload))
end

function Buddy.OnBoons(text)
    local wanted = tonumber(string.match(text, "^BF (%d+)$"))
    if wanted then
        local snapshot = Buddy.boonSnapshots and Buddy.boonSnapshots[wanted]
        if snapshot ~= nil then NetSend("EF " .. wanted .. " " .. tostring(CurrentRoomName()) .. " " .. (snapshot=="" and "-" or snapshot)) end
        return true
    end
    local version, scope, snapshot = string.match(text,"^EF (%d+) (%S+) (.+)$")
    if version then
        if scope ~= tostring(CurrentRoomName()) then return true end
        version=tonumber(version)
        Buddy.partnerSnapshots=Buddy.partnerSnapshots or {}
        Buddy.partnerSnapshots[version]=snapshot=="-" and "" or snapshot
        Buddy.partnerSnapshots[version-32]=nil
        if version >= (Buddy.partnerBoonVersion or 0) then
            Buddy.partnerBoonVersion=version
            Buddy.PartnerBoons=Buddy.partnerSnapshots[version]
        end
        return true
    end
    local deathRoom,deathPayload=string.match(text,"^CW (%S+) (%S+)$")
    if deathRoom then
        if deathRoom==tostring(CurrentRoomName()) then
            Buddy.peerDeathRoom=deathRoom
            Buddy.peerDeathPayload=deathPayload=="-" and "" or deathPayload
        end
        return true
    end
    local room, multiplier = string.match(text, "^CT (%S+) (%d+)$")
    if room then
        if room == tostring(CurrentRoomName()) then Buddy.PartnerSpawnMultiplier = tonumber(multiplier)/10000 end
        return true
    end
    if Buddy.OnAmmoState(text) or Buddy.OnVisual(text) or Buddy.OnProperty(text) or Buddy.OnClearEffect(text) then return true end
    local payload = string.match(text, "^EF (.+)$")
    if payload == nil then
        return false
    end

    Buddy.PartnerBoons = payload == "-" and "" or payload
    return true
end

-- Кладётся в игровом потоке, на каждое новое тело зеркала (оно создаётся в
-- каждой комнате голым) и на каждый новый набор даров.
function Buddy.ApplyBoons(actionPayload)
    local buddy = CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil
    local payload = actionPayload or Buddy.PartnerBoons
    if buddy == nil or buddy.ObjectId == nil or payload == nil or buddy.ObjectId ~= Buddy.Id
        or not IsPlaced(buddy.ObjectId) or ApplyWeaponPropertyChange == nil then
        return
    end

    local room = CurrentRun.CurrentRoom
    if not Buddy.LoadBoonAssets(payload) then return false end
    local state = Buddy.boonState
    local same = state ~= nil and state.id == buddy.ObjectId and state.room == room and state.payload == payload
    if same and state.complete then return true end

    -- Тело то же, дары сменились - прежние свойства снимаются тем же вызовом
    -- игры с `reverse`, которым она снимает их при потере дара.
    if not same and state ~= nil and state.id == buddy.ObjectId and state.room == room then
        state.rebased=state.rebased or {}
        local reset={}
        for _,rec in ipairs(state.applied or {}) do
            if rec.change.CoopResetWeapon and rec.weapon~="-" and not state.rebased[rec.weapon] then
                reset[rec.weapon]=true
            end
        end
        for weapon in pairs(reset) do
            -- Native constructors restore enum/reference fields together. This
            -- is the same unequip/equip path used when changing player kits.
            local ok,result=CoopNetProtectedCall("boon-reset-unequip",UnequipWeapon,
                {DestinationId=buddy.ObjectId,Name=weapon,UnloadPackages=false,CoopNetEcho=true})
            if not ok or result==false then state.complete=false return false end
            ok,result=CoopNetProtectedCall("boon-reset-equip",EquipWeapon,
                {DestinationId=buddy.ObjectId,Name=weapon,CoopNetEcho=true})
            if not ok or result==false then state.complete=false return false end
            Buddy.NoAimLine(buddy.ObjectId,weapon)
            state.rebased[weapon]=true
        end
        -- Remove each successful inverse immediately. Retrying a failed inverse
        -- must not multiply/divide already reverted properties a second time.
        for i=#(state.applied or {}),1,-1 do
            local rec=state.applied[i]
            if state.rebased[rec.weapon] or CoopNetProtectedCall("boon-reverse", Buddy.ApplyMirrorProperty, buddy, rec.weapon, rec.change, true) then
                if rec.token then state.done[rec.token]=nil end
                table.remove(state.applied,i)
            else
                state.complete=false
                return false
            end
        end
    end

    local applied = same and state.applied or {}
    local done = same and state.done or {}
    local complete = true
    local names = {}
    Buddy.Equipped = Buddy.Equipped or {}

    local occurrences={}
    for record in string.gmatch(payload, "[^;]+") do
        occurrences[record]=(occurrences[record] or 0)+1
        local what, trait, target, prop, value, kind, weapons =
            string.match(record, "^([EPWUT])|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)$")
        local tag = value ~= nil and string.sub(value, 1, 1) or nil
        local rest = value ~= nil and string.sub(value, 2) or nil
        local v = nil
        if tag == "b" then
            v = rest == "1"
        elseif tag == "m" and tonumber(rest) ~= nil then
            v = tonumber(rest) / 10000
        elseif tag == "s" then
            v = rest
        elseif tag == "x" then
            v = string.gsub(rest, "%x%x", function(c) return string.char(tonumber(c,16)) end)
        end

        if trait ~= nil and v ~= nil then
            -- Packet already names the resolved weapon set; do not expand again.
            local change = { ChangeValue = v, ChangeType = kind, ExcludeLinked = true }
            if what == "E" then
                change.EffectName = target
                change.EffectProperty = prop
            elseif what == "P" then
                change.ProjectileProperty = prop
                if string.sub(target, 1, 1) == "!" then
                    change.ExcludeProjectileName = string.sub(target, 2)
                else
                    change.ProjectileName = target ~= "-" and target or nil
                end
            elseif what == "U" then change.UnitProperty = prop
            elseif what == "T" then change.ThingProperty = prop
            else
                change.WeaponProperty = prop
            end
            local applicationIndex=0
            for w in string.gmatch(weapons, "[^,]+") do
                applicationIndex=applicationIndex+1
                -- Оружие зеркала надевается тем же `Buddy.NoAimLine` (в каждой
                -- комнате заново) - и сразу без линии прицела: надетое здесь
                -- оружие иначе ждало бы первого выстрела без защиты.
                if w ~= "-" then Buddy.NoAimLine(buddy.ObjectId, w) end
                local token=record.."/"..occurrences[record].."/"..w.."/"..applicationIndex
                if not done[token] then
                    -- A distinct change stores each weapon's own base value.
                    local one=ShallowCopyTable(change)
                    if CoopNetProtectedCall("boon-apply", Buddy.ApplyMirrorProperty, buddy, w, one, false) then
                        applied[#applied + 1] = { weapon = w, change = one, token=token }
                        done[token]=true
                    else complete=false end
                end
            end
            names[#names + 1] = (what == "E" and target or what) .. "." .. prop .. "=" .. tostring(v)
        end
    end

    -- Native AffectsUnit filters the other hero; owner remains a valid native homing/jump target.
        -- Owner must remain eligible for the stock FinalJumpToOwner; the scoped native filter excludes the other hero.
    if not Buddy.SetFriendlyProjectiles(MyHero()) then complete=false end
    -- Personal pickup traits must never turn the visual partner into a magnet.
    SetUnitProperty({DestinationId=buddy.ObjectId, Property="Magnetism", Value=0, CoopNetEcho=true})
    SetUnitProperty({DestinationId=buddy.ObjectId, Property="FriendlyToPlayer", Value=true, CoopNetEcho=true})
    Buddy.boonState = { id = buddy.ObjectId, room = room, payload = payload, applied = applied, done=done, complete=complete }
    NetLog("boons: the partner's effects on the mirror " .. tostring(buddy.ObjectId) .. ": " .. #applied ..
        " changes (" .. string.sub(table.concat(names, " "), 1, 300) .. ")")
    return complete
end

-- One readiness contract for every replayed action. A received packet is not
-- a completed action: its owner body and complete property version must exist.
function Buddy.ActionReady(event, skipProperties)
    if (_worldTime or 0)<(event.retryAt or -1) then return nil end
    local peer=CurrentRun and rawget(CurrentRun,"Hero2")
    if not peer or peer.ObjectId~=Buddy.Id or not IsPlaced(peer.ObjectId) then return nil end
    if event.room and event.room~=tostring(CurrentRoomName()) then return nil end
    if event.context and event.context~=CurrentRun.CurrentRoom then return nil end
    if event.dashAttack and not Buddy.DashAttackReady(peer.ObjectId,event) then return nil end
    if not skipProperties then
        local version=event.version or (event.args and event.args.CoopBoons)
        local snapshot=event.snapshot
        if version and version>0 then
            snapshot=Buddy.partnerSnapshots and Buddy.partnerSnapshots[version]
            if snapshot==nil then
                local now=_worldTime or 0
                if now-(event.askedAt or -99)>=0.05 then
                    NetSend("BF "..version) event.askedAt=now
                end
                return nil
            end
        end
        if snapshot==nil then snapshot=Buddy.PartnerBoons or "" end
        if Buddy.ApplyBoons(snapshot)~=true then Buddy.RetryAction(event) return nil end
    end
    event.context=event.context or CurrentRun.CurrentRoom
    return peer
end

function Buddy.RetryAction(event)
    event.retryAt=(_worldTime or 0)+0.05
    return false
end

-- Вторая встаёт РЯДОМ с первым, а не в ту же точку входа.
--
-- Точка входа у комнаты одна (`HeroEndPoint`), оба героя приходят в неё, и без
-- этого на обоих экранах один персонаж поверх другого (замерено 27.09:
-- `mine=40000@4957,3203 partner=1000004@4957,3203`). Раньше зеркало второй у
-- хозяина заводилось на `BESIDE` дальше по направлению входа и `Q` тянул туда
-- её героя; теперь её герой - правда о ней (`Buddy.HOST_DRIVES`), и в сторону
-- встаёт он сам, один раз за комнату, когда вход кончился и ввод открыт.
function Buddy.StepAside()
    if Buddy.HOST_DRIVES or Role() ~= "client" or CurrentRun == nil or Buddy.asideDone then
        return
    end

    local mine = MyHero()
    if mine == nil or mine.ObjectId == nil or not IsPlaced(mine.ObjectId) then
        return
    end
    if IsInputAllowed ~= nil and not IsInputAllowed({}) then
        return
    end

    local room = CurrentDeathAreaRoom or CurrentRun.CurrentRoom

    -- Вход комнаты ещё впереди: вторая сама зовёт `StartRoom` (`StartPendingRoom`)
    -- уже после загрузки карты, а между ними ввод открыт. Шаг в сторону в этот
    -- промежуток вход отменял - `RoomEntranceStandard` вёл героя обратно в
    -- `HeroEndPoint` (замерено в `B_Intro`: `stepped aside ... -> 4239,7875`, через
    -- 20 с `mine=4108,7776 partner=4112,7780`). `StartTime` ставит сам `StartRoom`
    -- (`RoomManager.lua:1959`) вместе с блоком ввода, который снимается после входа.
    if CurrentDeathAreaRoom == nil and (room == nil or room.StartTime == nil) then
        return
    end

    local endId = room ~= nil and room.HeroEndPoint or nil
    local at = GetLocation({ Id = mine.ObjectId })
    local stop = endId ~= nil and GetLocation({ Id = endId }) or nil
    if at == nil or type(at.X) ~= "number" or stop == nil or type(stop.X) ~= "number" then
        Buddy.asideDone = true
        return
    end

    -- Герой уже ушёл от точки входа - значит его ведёт человек, не трогаем.
    local ex, ey = at.X - stop.X, at.Y - stop.Y
    if ex * ex + ey * ey > 200 * 200 then
        Buddy.asideDone = true
        return
    end

    local ux, uy = nil, nil
    local start = room.HeroStartPoint ~= nil and GetLocation({ Id = room.HeroStartPoint }) or nil
    if start ~= nil and type(start.X) == "number" then
        local dx, dy = stop.X - start.X, stop.Y - start.Y
        local len = math.sqrt(dx * dx + dy * dy)
        if len > 30 then
            ux, uy = dx / len, dy / len
        end
    end
    if ux == nil then
        local okA, angle = pcall(GetAngle, { Id = mine.ObjectId })
        angle = okA and tonumber(angle) or nil
        if angle == nil then
            Buddy.asideDone = true
            return
        end
        ux, uy = math.cos(math.rad(angle)), math.sin(math.rad(angle))
    end

    Buddy.asideDone = true
    local wantX, wantY = stop.X + ux * Buddy.BESIDE, stop.Y + uy * Buddy.BESIDE
    local placed = pcall(Teleport, { Id = mine.ObjectId, DestinationId = mine.ObjectId, OffsetX = wantX - at.X, OffsetY = wantY - at.Y })
    if placed then Buddy.placementSerial = (Buddy.placementSerial or 0) + 1 end
    NetLog(string.format("buddy: stepped aside from the entry %.0f,%.0f -> %.0f,%.0f", at.X, at.Y, wantX, wantY))
end

-- Each copy reports its OWN hero, and both copies do it.
--
-- It used to be the host telling the client where both heroes were. That leaves
-- the host with nothing to correct its copy of the other person against, and it
-- showed: after the slots were mirrored, the partner's body sat a steady 205 px
-- off on the host's screen for as long as the room lasted, because nothing ever
-- told the host where that person actually was. The hero someone is playing is
-- the truth about that hero; the other machine only mirrors it.
--
-- 08.09.2026, после отказа от чужого мода: рассказывает ТОЛЬКО хозяин.
--
-- Ввод у клиента заблокирован целиком (`AddInputBlock "CoopNetMirror"`), его
-- герой стоит на месте, и присланная им точка стала не правдой, а якорем:
-- хозяин каждым пакетом тянул соседа обратно, а `Buddy.Drive` толкал вперёд.
-- В логе это выглядело как бег на месте — `acts: p2 ZagreusRun` при неизменных
-- координатах `p2 id 1000001 at 1866,5172` десять строк подряд.
--
-- Теперь оба тела ведёт хозяин, он же и рассказывает про оба: `P` — про своего
-- героя, `Q` — про соседа. Клиент не шлёт ничего и ставит у себя обе точки.
--
-- 27.09, две машины: СНОВА каждая копия рассказывает о своём герое.
--
-- Ввод второй давно не заблокирован: её герой ходит от её же пада, со всеми
-- скольжениями вдоль стен, как у игрока. А зеркало у хозяина шло `Move` к
-- метке в 300 px по стику - через поиск пути, в обход препятствий, - и `Q`
-- тянул её собственного героя на этот обходной путь. Замерено 27.09 в
-- `RoomOpening` на двух машинах: стик вниз-вправо (`25500,15700`), её герой
-- сделал шаг вниз-вправо (`3842,5121 -> 3869,5137`) и был утащен вверх-вправо
-- вслед за зеркалом (`-> 4435,4803`) - человек жмёт в одну сторону, а идёт в
-- другую. Правда о герое у того, кто им играет; хозяин его только показывает
-- (`Buddy.HOST_DRIVES`).
Buddy.HOST_DRIVES = false

function Buddy.OwnHealthChanged()
    if CurrentRun == nil or (Role() == "client" and Buddy.HOST_DRIVES) then return false end
    local mine = MyHero()
    local room = CurrentRoomName()
    if mine == nil or mine.ObjectId == nil or room == nil then return false end
    local health = math.floor(tonumber(mine.Health) or 0)
    return Buddy.sentHealthRun ~= CurrentRun or Buddy.sentHealthHero ~= mine
        or Buddy.sentHealthRoom ~= room or Buddy.sentHealthValue ~= health
end

function Buddy.MotionTick()
  local hero=MyHero(); if not hero or not hero.ObjectId then return end
  local pos=GetLocation({Id=hero.ObjectId}); if not pos then return end
  local t=_worldTime or 0
  local id=hero.ObjectId
  local room=CurrentRun and CurrentRun.CurrentRoom
  local m=Buddy.mtx
  local reset=false
  if not m then reset=true
  else
    if m.id~=id or m.room~=room then reset=true
    elseif t~=m.t then
      local dt=t-m.t
      if dt<0 or dt>0.12 then reset=true end
    end
  end
  if reset then
    m={id=id,room=room,t=t,x=pos.X,y=pos.Y,vx=0,vy=0,seq=m and m.seq or 0,actionSerial=m and m.actionSerial or 0,clip=nil,clipStart=t}
    Buddy.mtx=m
  else
    if t==m.t then return end
    local dt=t-m.t
    local dx=pos.X-m.x; local dy=pos.Y-m.y
    local d=math.sqrt(dx*dx+dy*dy)
    local vx,vy=0,0
    if d>=0.1 then
      vx=dx/dt; vy=dy/dt
      if math.sqrt(vx*vx+vy*vy)>1100 then vx=0; vy=0 end
    end
    m.vx=vx; m.vy=vy
    m.t=t; m.x=pos.X; m.y=pos.Y
  end
end

function Buddy.MotionTag(clip,move,hp)
  local m=Buddy.mtx or {seq=0,actionSerial=0}
  Buddy.mtx=m
  local t=_worldTime or 0
  m.seq=(m.seq or 0)+1
  if m.clip~=clip then
    m.actionSerial=(m.actionSerial or 0)+1
    m.clip=clip
    m.clipStart=t
  end
  local age=0
  if m.clipStart then
    age=t-m.clipStart
    if age<0 then age=0 elseif age>60 then age=60 end
  end
  local vx,vy=0,0
  if m.t and t-m.t<=0.12 and hp>0 and move~=0 and (clip:match("^ZagreusRun") or clip:match("^ZagreusWalk") or clip:match("^ZagreusStart")) then
    vx,vy=m.vx or 0,m.vy or 0
  end
  return string.format(" M1 %d %.2f %.2f %d %.3f",m.seq,vx,vy,m.actionSerial,age)
end

local function StreamOwnHero()
    if CurrentRun == nil or (Role() == "client" and Buddy.HOST_DRIVES) then
        return
    end

    local room = CurrentRoomName()
    if room == nil then
        return
    end

    local mine = MyHero()
    if mine == nil or mine.ObjectId == nil or not IsPlaced(mine.ObjectId) then
        return
    end

    local at = GetLocation({ Id = mine.ObjectId })
    if at == nil or type(at.X) ~= "number" then
        return
    end

    local facing = GetAngle({ Id = mine.ObjectId }) or 0

    -- Здоровье тоже своё: обе копии считают бой сами, и без этого оно
    -- разъезжается - замерено, у хоста напарник стоял на 30, а у себя тот же
    -- человек видел 50. Хозяин героя тот, кто им играет.
    local health = math.floor(tonumber(mine.Health) or 0)

    -- И то, что герой сейчас играет. Ввод обычно даёт ту же анимацию на обеих
    -- машинах сам, но там, где не даёт - подхват предмета, реакция на урон,
    -- презентация - партнёр остаётся стоять. Имя клипа отдаёт сам движок.
    local clip = GetAnimationName({ Id = mine.ObjectId }) or "-"

    if NetUnitDash ~= nil and Buddy.dashDelta == nil and (Buddy.dashSerial or 0) > 0 then
        local dx, dy = NetUnitDash(mine.ObjectId)
        if dx ~= nil then
            Buddy.dashDelta = { x = dx, y = dy }
            Buddy.dashPublished = Buddy.dashSerial
            NetLog(string.format("motion: own dash %d delta %.3f %.3f", Buddy.dashSerial, dx, dy))
        end
    end
    local delta = Buddy.dashDelta or { x = 0, y = 0 }
    local move=Buddy.OwnerMoveFraction(mine.ObjectId) or -1
    NetSend(string.format("P %s %.3f %.3f %d %d %s %.4f %d %s %.3f %.3f %d %d %d %.4f", room, at.X, at.Y, math.floor(facing), health, clip, _worldTime or 0, Buddy.dashPublished or 0, Buddy.dashWeapon or "RushWeapon", delta.x, delta.y, Buddy.placementSerial or 0, Buddy.hitSerial or 0, Buddy.dashVersion or Buddy.boonVersion or 0, move)..Buddy.MotionTag(clip,move,health))

    -- Track exactly what the existing P packet published. A changed health
    -- value must not wait for the game clock during native hit-stop/last stand.
    Buddy.sentHealthRun, Buddy.sentHealthHero = CurrentRun, mine
    Buddy.sentHealthRoom, Buddy.sentHealthValue = room, health

    -- И про соседа — только если его ведёт эта же копия.
    local mate = rawget(CurrentRun, "Hero2")
    if Buddy.HOST_DRIVES and Role() == "host" and mate ~= nil and mate.ObjectId ~= nil and IsPlaced(mate.ObjectId) then
        local mp = GetLocation({ Id = mate.ObjectId })
        if mp ~= nil and type(mp.X) == "number" then
            NetSend(string.format("Q %s %d %d %d %d %s", room, math.floor(mp.X), math.floor(mp.Y),
                math.floor(GetAngle({ Id = mate.ObjectId }) or 0),
                math.floor(tonumber(mate.Health) or 0),
                GetAnimationName({ Id = mate.ObjectId }) or "-"))
        end
    end
end

-- ------------------------------------------------------------------ враги
--
-- Герои сходятся сами, потому что обе копии считают их из одного ввода. С
-- врагами так не выйдет: их ведёт ИИ, а он смотрит на своего героя, кидает свои
-- кости и бьёт по своему решению. Замерено - в бою у хоста оставалось 2 живых
-- врага с 320 хп, у клиента в тот же момент состав был другой. Значит нужен
-- хозяин, и это хост.
--
-- Опознаётся враг не по ObjectId - тот выдаёт движок на каждой машине свой, и
-- одинаковым он не бывает. Ключ собирается из того, что детерминировано:
-- комната, имя врага и его порядковый номер среди таких же за забег. Этот
-- счётчик игра ведёт сама (SpawnRecord, RoomManager.lua:4201), а единственная
-- точка, через которую проходят все шестнадцать путей спавна - SetupEnemyObject
-- (RoomManager.lua:3990), там же враг попадает в ActiveEnemies. Ключ и берётся
-- оттуда.
local aiSilencedIds = nil

-- Враги второй копии, которым хозяин ещё не назвал ключ.
--
-- Пока ключа нет, враг для сети не существует: события по нему не применяются и
-- не теряются - они просто ждут, пока найдётся имя. Это лучше прежнего, где имя
-- придумывалось на месте и не совпадало с хозяйским.
-- Счётчики держим в таблице, а не отдельными переменными.
--
-- В Lua на один файл можно объявить не больше 200 локальных, и мы в это упёрлись
-- ровно на этой правке: 201-я переменная - и компилятор отказывается собирать
-- файл, а загрузчик Hades молчит. Симптом тот же, что от CRLF и кириллицы: мод
-- не грузится вовсе, в логе ни строки, окна без роли в заголовке, обе копии
-- стоят в меню. Замерено: `локальных в главном чанке: 201`.
local enemyWaiting = {}
local enemyKeyStats = { matched = 0, lost = 0, queue = {}, deaths = 0, flying = {} }

-- Есть ли на карте второй копии СВОЙ такой враг - расставленный картой (босс,
-- мини-босс, враг комнаты), которого её же скрипты комнаты вот-вот поднимут
-- или уже подняли без ключа. Тогда под ключ хозяина берётся он, а не зеркало:
-- замерено 28.09 у Мегеры - вторая получила ключ раньше своей активации,
-- подняла зеркало, а её собственная Мегера осталась жить своим ИИ со своим
-- здоровьем (`Harpy#50002=4870/5060` против `3650/4400` у хозяина, на её экране
-- полоса босса почти полная). Разбор - findings/босс-дважды-у-второй.md.
enemyKeyStats.OwnHere = function(name)
    if GetInactiveIdsByType ~= nil then
        for _, id in ipairs(GetInactiveIdsByType({ Name = name }) or {}) do
            return true
        end
    end
    for _, id in ipairs(GetIdsByType({ Name = name }) or {}) do
        if enemyKey[id] == nil then
            return true
        end
    end
    return false
end

-- ИИ врагов под ключом хозяина у второй не запускается вовсе.
--
-- Гашение по месту (`SilenceAI` на первом пакете положения) разовое, а игра
-- запускает ИИ заново: после вступления босса (`SetupAI`) и на каждой смене
-- стадии (`HydraStageTransition` -> `SetAI`, `EventPresentation.lua:3074`).
-- Замерено 28.09 на Гидре: на пороге 0.66 у второй поднялись свои головы по её
-- Пакту (`HydraHeadLavamaker=471,5` - у хозяина таких нет, у него 410), итого
-- голов у неё 5 против 3 у хозяина. Вход в ИИ один на всех - `SetupAI`
-- (`RoomManager.lua:4367`) и `SetAI` (`EnemyAI.lua:4092`).
-- Значки эффектов на юните без таблицы Lua.
--
-- Замерено 28.09: игра второй упала - `CombatPresentation.lua:567: attempt to
-- index local 'enemy' (a nil value)`: `UpdateHealthBar(nil)` из
-- `UpdatePoisonEffectStacks`/`UpdateRuptureEffectStacks`/
-- `UpdateChillEffectStacks` (`CombatPresentation.lua:212, 262, 323`) - движок
-- отдал эффект юниту, у которого нет таблицы (`TriggeredByTable = nil`), а
-- `CreateHealthBar(nil)` игра пропускает (`:67`), `UpdateHealthBar(nil)` - нет.
-- В одиночной игре такого юнита не бывает; вдвоём - бывает (чей - пишем в лог).
-- Полосы у такого юнита нет, значков ставить некуда: пропускаем.
enemyKeyStats.InstallEffectGuard = function()
    if enemyKeyStats.effectGuard or UpdateHealthBar == nil then
        return
    end
    enemyKeyStats.effectGuard = true

    local realBar = UpdateHealthBar
    local told = 0
    UpdateHealthBar = function(enemy, ...)
        if enemy == nil then
            told = told + 1
            if told <= 5 then
                NetLog("hud: health bar update for a unit without a Lua table skipped (" .. tostring(told) .. ")")
            end
            return
        end
        return realBar(enemy, ...)
    end

    for _, name in ipairs({ "UpdatePoisonEffectStacks", "UpdateRuptureEffectStacks" }) do
        local real = _G[name]
        if type(real) == "function" then
            _ENV[name] = function(args, ...)
                if args ~= nil and args.TriggeredByTable == nil then
                    NetLog("hud: " .. name .. " on unit " .. tostring(args.triggeredById) .. " (" ..
                        tostring(GetName ~= nil and args.triggeredById ~= nil and GetName({ Id = args.triggeredById })) ..
                        ") that has no Lua table - skipped")
                    return
                end
                return real(args, ...)
            end
        end
    end

    local realChill = UpdateChillEffectStacks
    if type(realChill) == "function" then
        UpdateChillEffectStacks = function(unit, unitId, ...)
            if unit == nil then
                NetLog("hud: UpdateChillEffectStacks on unit " .. tostring(unitId) .. " that has no Lua table - skipped")
                return
            end
            return realChill(unit, unitId, ...)
        end
    end

    NetLog("hud: effect stack guard installed")
end

enemyKeyStats.InstallAIGate = function()
    if enemyKeyStats.aiGate or SetupAI == nil or SetAI == nil then
        return
    end
    enemyKeyStats.aiGate = true

    local realSetupAI, realSetAI = SetupAI, SetAI
    local told = {}
    local function hostDriven(enemy)
        return Role() == "client" and enemy ~= nil and enemy.ObjectId ~= nil and enemyKey[enemy.ObjectId] ~= nil
    end
    local function say(enemy, what)
        if not told[enemy.ObjectId] then
            told[enemy.ObjectId] = true
            NetLog("enemies: " .. tostring(enemyKey[enemy.ObjectId]) .. " - " .. what .. " not started here, the host drives it")
        end
    end

    SetupAI = function(currentRun, enemy, ...)
        if hostDriven(enemy) then
            say(enemy, "SetupAI")
            return
        end
        return realSetupAI(currentRun, enemy, ...)
    end

    SetAI = function(newAI, enemy, currentRun, ...)
        if hostDriven(enemy) then
            say(enemy, "SetAI")
            return
        end
        return realSetAI(newAI, enemy, currentRun, ...)
    end

    NetLog("enemies: AI gate installed")
end

-- Принять ключ, назначенный хозяином, и найти под него своего врага.
-- `hp`/`maxHp` - здоровье у хозяина: свой враг второй копии считан с её
-- прогрессии (Пакт, адский режим), и без выравнивания полосы расходятся.
function enemyKeyStats.IsPreplacedFuse(id,enemy,wanted)
    if type(id)~="number" or id<=0 or id>2147483647 or id~=math.floor(id) or type(enemy)~="table" or enemy.ObjectId~=id then return false end
    local name=enemy.Name
    local health,maximum=tonumber(enemy.Health),tonumber(enemy.MaxHealth)
    return type(name)=="string" and name:match("^[%w_%-]+$")~=nil and name~="GunBombUnit"
        and (wanted==nil or wanted==name) and EnemyData and EnemyData[name]~=nil and not enemy.IsDead
        and type(enemy.FuseDuration)=="number" and enemy.FuseDuration>0 and enemy.FuseDuration<math.huge
        and health~=nil and health>0 and health<math.huge and maximum~=nil and maximum>0 and maximum<math.huge
end

function enemyKeyStats.OfferPreplacedFuses(name,key)
    if Role()~="client" or CurrentDeathAreaRoom~=nil or not CurrentRun or not ActiveEnemies then return 0 end
    if type(key)~="string" or key:match("^([^/]+)/")~=CurrentRoomName() then return 0 end
    local count=0
    for id,enemy in pairs(ActiveEnemies) do
        if enemyKeyStats.IsPreplacedFuse(id,enemy,name) and enemyKey[id]==nil and IsPlaced(id) then
            local queued=false
            for index,pending in ipairs(enemyWaiting) do
                if type(pending)=="table" and pending.ObjectId==id then enemyWaiting[index]=enemy queued=true break end
            end
            if not queued then enemyWaiting[#enemyWaiting+1]=enemy count=count+1 end
        end
    end
    return count
end

local function TakeEnemyKey(key, name, x, y, hp, maxHp)
    enemyKeyStats.OfferPreplacedFuses(name,key)
    local best = nil
    local bestIndex = nil
    local bestGap = nil

    for index, enemy in ipairs(enemyWaiting) do
        if enemy ~= nil and not enemy.IsDead and enemy.Name == name and enemy.ObjectId ~= nil
            and enemyKey[enemy.ObjectId] == nil and IsPlaced(enemy.ObjectId) then
            local at = GetLocation({ Id = enemy.ObjectId })

            if at ~= nil and type(at.X) == "number" then
                local gap = (at.X - x) ^ 2 + (at.Y - y) ^ 2

                if bestGap == nil or gap < bestGap then
                    bestGap = gap
                    best = enemy
                    bestIndex = index
                end
            end
        end
    end

    if best == nil then
        -- Ключ пришёл раньше, чем у нас появился враг: хозяин спавнит первым.
        --
        -- Замерено: из семи ключей три упали в пустоту, и те враги остались
        -- безымянными - для сети их будто нет. Отсюда и разошедшиеся волны:
        -- `хост live=3 [LightRanged x3]` против `клиент live=1 [HeavyMelee]`.
        -- Поэтому ключ не выбрасываем, а откладываем и пробуем снова, пока враг
        -- не появится.
        enemyKeyStats.lost = enemyKeyStats.lost + 1
        enemyKeyStats.queue[#enemyKeyStats.queue + 1] = { key = key, name = name, x = x, y = y, at = _worldTime or 0,
            hp = hp, maxHp = maxHp }

        if enemyKeyStats.lost <= 3 or enemyKeyStats.lost % 20 == 0 then
            NetLog("enemies: nobody to take key " .. key .. " yet, queued (" ..
                tostring(enemyKeyStats.lost) .. ")")
        end
        return
    end

    table.remove(enemyWaiting, bestIndex)

    enemyKey[best.ObjectId] = key
    enemyByKey[key] = best
    enemyKeyStats.matched = enemyKeyStats.matched + 1

    local wasHp, wasMax = best.Health, best.MaxHealth
    if hp ~= nil and maxHp ~= nil and maxHp > 0 then
        best.MaxHealth = maxHp
        best.Health = math.min(hp, maxHp)
    end

    local boss = best.IsBoss or (EnemyData ~= nil and EnemyData[name] ~= nil and EnemyData[name].IsBoss)
    if boss then
        -- Своим уроном вторая босса не убивает (`Combat.lua:813`): его смерть
        -- решает хозяин и присылает `K`.
        best.CannotDieFromDamage = true
        NetLog(string.format("enemies: boss key %s taken by our own %s (id %s), health %s/%s -> %s/%s", key, name,
            tostring(best.ObjectId), tostring(wasHp), tostring(wasMax), tostring(best.Health), tostring(best.MaxHealth)))
    elseif enemyKeyStats.matched <= 3 or enemyKeyStats.matched % 20 == 0 then
        NetLog(string.format("enemies: key %s taken, %d px away (%d matched)", key,
            math.floor(math.sqrt(bestGap or 0)), enemyKeyStats.matched))
    end
end

-- Разобрать отложенные ключи. Зовётся из насоса, а не из приёма пакетов:
-- враг появляется своим чередом, и попытка имеет смысл именно потом.
function enemyKeyStats.BindDeadPreplacedFuse(key,name,x,y)
    if Role()~="client" or CurrentDeathAreaRoom~=nil or not CurrentRun or not ActiveEnemies
        or not(enemyKeyStats.dead and enemyKeyStats.dead[key]) then return false end
    local room=type(key)=="string" and key:match("^([^/]+)/")
    if room~=CurrentRoomName() or not enemyKeyStats.Ready or not enemyKeyStats.Ready(room)
        or type(x)~="number" or type(y)~="number" or x~=x or y~=y
        or math.abs(x)==math.huge or math.abs(y)==math.huge then return false end
    local target=enemyByKey[key]
    if target==nil then
        local available=false
        for id,enemy in pairs(ActiveEnemies) do
            if enemyKeyStats.IsPreplacedFuse(id,enemy,name) and not enemy.PostFuseRevive
                and enemyKey[id]==nil and IsPlaced(id) then available=true break end
        end
        if not available then return false end
        -- Match an existing local actor only. An old identity must neither
        -- raise a replacement nor reset health from its stale S snapshot.
        TakeEnemyKey(key,name,x,y)
        target=enemyByKey[key]
    end
    if target and enemyKeyStats.IsPreplacedFuse(target.ObjectId,target,name)
        and not target.PostFuseRevive and IsPlaced(target.ObjectId) then
        enemyKeyStats.toKill=enemyKeyStats.toKill or {}
        enemyKeyStats.toKill[key]=true
        return true
    end
    return false
end

local function TakeQueuedEnemyKeys()
    if #enemyKeyStats.queue == 0 then
        return
    end

    local now = _worldTime or 0
    local kept = {}

    for _, item in ipairs(enemyKeyStats.queue) do
        -- Своего (расставленного картой) ждём дольше: босса её копия поднимает
        -- после вступления, это десятки секунд.
        local patience = 6.0
        if item.own then
            patience = (EnemyData ~= nil and EnemyData[item.name] ~= nil and EnemyData[item.name].IsBoss) and 45.0 or 12.0
        end

        if enemyByKey[item.key] ~= nil then
            -- Уже нашёлся.
        elseif now - item.at > patience then
            -- Врага так и нет. Дальше держать бессмысленно: либо он умер до
            -- появления, либо комната сменилась. Свой так и не поднялся - тогда
            -- зеркало, как для обычного врага.
            if item.own and enemyKeyStats.Spawn ~= nil then
                NetLog("enemies: our own " .. tostring(item.name) .. " never came up for " .. item.key .. ", raising a mirror")
                enemyKeyStats.Spawn(item.key, item.name, item.x, item.y, item.hp, item.maxHp)
            else
                NetLog("enemies: giving up on key " .. item.key)
            end
        else
            local before = enemyKeyStats.lost
            TakeEnemyKey(item.key, item.name, item.x, item.y, item.hp, item.maxHp)

            if enemyByKey[item.key] == nil then
                -- Не нашёлся снова: TakeEnemyKey положил его в очередь заново,
                -- поэтому берём последний элемент и переносим сюда, сохранив
                -- исходное время ожидания.
                local again = enemyKeyStats.queue[#enemyKeyStats.queue]
                enemyKeyStats.queue[#enemyKeyStats.queue] = nil
                enemyKeyStats.lost = before

                if again ~= nil then
                    again.at = item.at
                    again.own = item.own
                    kept[#kept + 1] = again
                end
            end
        end
    end

    enemyKeyStats.queue = kept
end

local roomSync = { announced = nil, toStart = nil, pending = nil, depth = 0, loading = false }
roomSync.nativeSend = NetSend
NetSend = function(message)
    return roomSync.nativeSend(message, roomSync.peerVM or "*")
end

function Buddy.EffectScope()
    return roomSync.ActivityScope()
end

-- Boss AI belongs to the host, including the phase immunity that its staged
-- AI releases. Replica damage must not run a second, abandoned phase machine.
function roomSync.IsPhaseBoss(enemy)
    local data = enemy and EnemyData and EnemyData[enemy.Name]
    return enemy ~= nil and (enemy.IsBoss == true or enemy.Phases ~= nil
        or (data ~= nil and data.IsBoss == true))
end

function roomSync.RestoreBossAuthority(context)
    for enemy, original in pairs(context and context.controlled or {}) do
        if CurrentRun == context.run and CurrentRun.CurrentRoom == context.room
            and enemyByKey[original.key] == enemy and not enemy.IsDead and IsPlaced(enemy.ObjectId) then
            enemy.AIEndHealthThreshold = original.threshold
            enemy.CannotDieFromDamage = original.cannotDie
            local flags = enemy.InvulnerableFlags or {}
            flags.CoopNetHostPhase = nil
            flags.Generic = original.generic
            enemy.InvulnerableFlags = flags
            if next(flags) ~= nil or next(enemy.PersistentInvulnerableFlags or {}) ~= nil then
                SetInvulnerable({ Id = enemy.ObjectId })
            else SetVulnerable({ Id = enemy.ObjectId }) end
        end
    end
end

function roomSync.BossContext()
    local run = CurrentRun
    local room = run and run.CurrentRoom
    local role = Role()
    if not room or CurrentDeathAreaRoom ~= nil or (role ~= "host" and role ~= "client") then
        roomSync.RestoreBossAuthority(roomSync.bossContext)
        roomSync.bossContext = nil
        return nil
    end
    local context = roomSync.bossContext
    if not context or context.run ~= run or context.room ~= room
        or context.role ~= role or context.peer ~= roomSync.peerVM then
        roomSync.RestoreBossAuthority(context)
        roomSync.bossContextSerial = (roomSync.bossContextSerial or 0) + 1
        context = { run = run, room = room, role = role, peer = roomSync.peerVM,
            token = roomSync.bossContextSerial, snapshots = {}, controlled = {}, lastRequest = nil,
            peerToken = nil, sentAt = nil }
        roomSync.bossContext = context
    end
    return context
end

function roomSync.ApplyBossAuthority(enemy, key)
    local context = roomSync.BossContext()
    local state = context and context.snapshots[key]
    if not context or context.role ~= "client" or not state
        or enemyByKey[key] ~= enemy or not roomSync.IsPhaseBoss(enemy)
        or enemy.IsDead or not IsPlaced(enemy.ObjectId) then return false end

    -- Generic is the stock phase flag. Named effects retain their own lifetime.
    local flags = enemy.InvulnerableFlags or {}
    if not context.controlled[enemy] then
        context.controlled[enemy] = { key = key, threshold = enemy.AIEndHealthThreshold,
            cannotDie = enemy.CannotDieFromDamage, generic = flags.Generic }
    end
    enemy.InvulnerableFlags = flags
    flags.Generic = nil
    flags.CoopNetHostPhase = state.invulnerable and true or nil
    enemy.AIEndHealthThreshold = nil
    enemy.CannotDieFromDamage = true
    local protected = next(flags) ~= nil or next(enemy.PersistentInvulnerableFlags or {}) ~= nil
    if protected then SetInvulnerable({ Id = enemy.ObjectId })
    else SetVulnerable({ Id = enemy.ObjectId }) end
    return true
end

function roomSync.OnBossAuthority(message)
    local token, scope = message:match("^BQ1 (%d+) (%S+)$")
    if token then
        local context = roomSync.BossContext()
        token = tonumber(token)
        if context and context.role == "host" and scope == roomSync.ActivityScope()
            and token > 0 and token < 9007199254740991
            and (context.peerToken == nil or token >= context.peerToken) then
            if context.peerToken ~= token then context.sentAt = nil end
            context.peerToken = token
        end
        return true
    end
    local revision, key, protected
    token, scope, revision, key, protected = message:match("^BS1 (%d+) (%S+) (%d+) (%S+) ([01])$")
    if not token then return false end
    local context = roomSync.BossContext()
    if not context or context.role ~= "client" or tonumber(token) ~= context.token
        or scope ~= roomSync.ActivityScope() or key:match("^([^/]+)/") ~= CurrentRoomName() then return true end
    revision = tonumber(revision)
    if revision < 0 or revision >= 9007199254740991 then return true end
    local previous = context.snapshots[key]
    if not previous or revision > previous.revision then
        context.snapshots[key] = { revision = revision, invulnerable = protected == "1" }
    end
    return true
end

function roomSync.PumpBossAuthority()
    local context = roomSync.BossContext()
    if not context then return end
    local now = _worldTime or 0
    if context.role == "client" then
        if not context.lastRequest or now < context.lastRequest or now-context.lastRequest >= .5 then
            NetSend("BQ1 " .. context.token .. " " .. roomSync.ActivityScope())
            context.lastRequest = now
        end
        for key in pairs(context.snapshots) do
            local enemy = enemyByKey[key]
            if enemy then roomSync.ApplyBossAuthority(enemy, key) end
        end
        return
    end
    if not context.peerToken or (context.sentAt and now >= context.sentAt and now-context.sentAt < .1) then return end
    context.sentAt = now
    for key, enemy in pairs(enemyByKey) do
        if roomSync.IsPhaseBoss(enemy) and not enemy.IsDead and IsPlaced(enemy.ObjectId) then
            roomSync.bossStateSerial = (roomSync.bossStateSerial or 0) + 1
            NetSend(string.format("BS1 %d %s %d %s %d", context.peerToken, roomSync.ActivityScope(),
                roomSync.bossStateSerial, key, IsInvulnerable({ Id = enemy.ObjectId }) and 1 or 0))
        end
    end
end

function roomSync.ClampBossPeerHit(victim, hit)
    if Role() ~= "host" or not roomSync.IsPhaseBoss(victim) then return true end
    if IsInvulnerable({ Id = victim.ObjectId }) or next(victim.InvulnerableFlags or {}) ~= nil
        or next(victim.PersistentInvulnerableFlags or {}) ~= nil then
        -- A rejected prediction still needs a fresh authoritative revision.
        -- Otherwise equal-revision snapshots leave the client's predicted HP
        -- (possibly zero) in place until somebody damages this boss again.
        enemyKeyStats.RepublishHealth(victim, enemyKey[victim.ObjectId])
        return false
    end
    local threshold = victim.AIEndHealthThreshold
    if threshold ~= nil and type(victim.MaxHealth) == "number" then
        local available = math.max(0, victim.Health-victim.MaxHealth*threshold+1)
        if hit.delta then hit.delta.health = math.min(hit.delta.health, available)
        else hit.amount = math.min(hit.amount, available) end
    end
    return true
end
local encounterState = { hooked = false, real = nil, pending = nil, counted = false, counts = {} }

-- Предметы в комнате - общие на двоих: оболы, тьма, ключи.
--
-- Заказчик спросил, подбираются ли все ресурсы. Подбираются, но у каждой копии
-- СВОИ: замерено в одной комнате - у хозяина `MoneyDrop=0 MetaPointDrop=1
-- money=345`, у второй копии `MetaPointDrop=0 money=115`. Так вышло потому,
-- что консумабл создаёт каждая копия сама (`CreateConsumableItem`,
-- `Interactables.lua:931`), по сети он не едет, и подбор одним ничего не меняет
-- у другого.
--
-- Правило то же, что и во всём остальном: мир ведёт хозяин, прогресс личный.
-- Предмет один на двоих, а тьма и оболы идут тому, кто его поднял.
local loot = { keys = {}, byKey = {}, taken = {}, made = 0, hooked = false }

-- Забыть врагов прошлой комнаты. Зовётся на загрузке карты.
local function ForgetEnemies()
    enemyKey = {}
    enemyByKey = {}
    enemyWaiting = {}
    loot.keys = {}
    loot.byKey = {}
    loot.taken = {}
    loot.made = 0
    encounterState.counts = {}
    enemyKeyStats.queue = {}
    enemyKeyStats.dead = {}
    encounterState.overRoom = nil

    -- Приказы на подъём НЕ выбрасываем.
    --
    -- Их присылают, пока вторая копия ещё грузит карту, а эта уборка как раз на
    -- загрузке и происходит - выброшенным оказывался ровно первый состав новой
    -- комнаты. Замерено: у хозяина при входе 13 врагов, у второй копии 0, а со
    -- второй волны и дальше всё совпадало. Лишнего не накопится: приказ живёт
    -- 30 секунд и выполняется только в своей комнате.

    -- Метки живут ровно столько же, сколько ключи: комната сменилась - тел уже
    -- нет, а метки остались бы висеть в мире и в таблице.
    if DropEnemyMarkersRef ~= nil then
        DropEnemyMarkersRef()
    end

    if aiSilencedIds ~= nil then
        for id in pairs(aiSilencedIds) do
            aiSilencedIds[id] = nil
        end
    end
end
-- Перехват спавна - одной таблицей: предел Lua 200 локальных на файл.
-- A Lucifer orb is owned by the player who created its native projectile.
-- The stock OnSpawn still has that identity here; Powers.lua discards it and
-- otherwise starts a second local-player damage loop on the spectator's VM.
function enemyKeyStats.ReplaceHostVM(previous, identity)
    if Role() ~= "client" or previous == nil or previous == identity then return end
    -- Room/name/ordinal keys can be reused by a restarted host in this room.
    -- Retire the previous namespace without gameplay deaths or loot.
    local retirement = { run = CurrentRun, room = CurrentRun and CurrentRun.CurrentRoom, actors = {} }
    for key, enemy in pairs(enemyByKey) do
        if enemy and enemy.ObjectId and enemyKey[enemy.ObjectId] == key then
            retirement.actors[#retirement.actors + 1] = { enemy = enemy, id = enemy.ObjectId }
            enemy.CoopNetRetiredAuthority = previous
            enemy.IsDead = true
        end
    end
    enemyKeyStats.authorityRetirements = enemyKeyStats.authorityRetirements or {}
    enemyKeyStats.authorityRetirements[#enemyKeyStats.authorityRetirements + 1] = retirement
    enemyKey, enemyByKey, enemyWaiting = {}, {}, {}
    enemyKeyStats.queue, enemyKeyStats.orders, enemyKeyStats.dead = {}, {}, {}
    enemyKeyStats.toKill, enemyKeyStats.toHurt, enemyKeyStats.cull = {}, {}, {}
    enemyKeyStats.flying, enemyKeyStats.shotQueue, enemyKeyStats.shotSpawns = {}, {}, {}
    enemyKeyStats.shotRoom, enemyKeyStats.volleyRoom, enemyKeyStats.replayingShot = nil, nil, nil
    enemyKeyStats.hostHealthState, enemyKeyStats.seenHostHealth = nil, nil
    enemyKeyStats.healthRun, enemyKeyStats.healthRoom, enemyKeyStats.healthPeer = nil, nil, nil
    roomSync.fuseSeen, roomSync.fuseQueue = {}, {}
    NetLog("enemies: retired host VM namespace " .. previous .. ", awaiting game-thread cleanup")
end

function enemyKeyStats.PumpAuthorityRetirements()
    local retirements = enemyKeyStats.authorityRetirements
    if not retirements then return end
    -- OwnHere queries native bodies. Keep Ready=false until old bodies are
    -- removed, so a superseded actor cannot become an unbound local spawn.
    for _, retirement in ipairs(retirements) do
        if CurrentRun == retirement.run and CurrentRun and CurrentRun.CurrentRoom == retirement.room then
            for _, item in ipairs(retirement.actors) do
                local enemy, id = item.enemy, item.id
                if ActiveEnemies and ActiveEnemies[id] == enemy and enemyKey[id] == nil then
                    if IsPlaced(id) then
                        SetUnitProperty({ DestinationId = id, Property = "NoAllegiance", Value = true })
                        SetUnitProperty({ DestinationId = id, Property = "OnDeathWeapon", Value = "null" })
                        SetThingProperty({ DestinationId = id, Property = "StopsProjectiles", Value = false })
                        CleanupEnemy(enemy)
                    end
                    ActiveEnemies[id] = nil
                    if RequiredKillEnemies then RequiredKillEnemies[id] = nil end
                    if MapState and MapState.ActiveObstacles then MapState.ActiveObstacles[id] = nil end
                    if IsPlaced(id) then Destroy({ Id = id }) end
                end
            end
        end
    end
    enemyKeyStats.authorityRetirements = nil
end

function Buddy.GunBombScope()
    -- This closure is declared after the local roomSync binding. Early power
    -- helpers call through Buddy rather than accidentally capturing a global.
    return roomSync.ActivityScope()
end

function Buddy.GunBombSpawnOwner(enemy, args)
    local context = Buddy.gunBombs
    local remote = context and (context.creating or context.remoteById[enemy.ObjectId])
    if remote then return rawget(CurrentRun, "Hero2"), remote end
    local id = enemy.CoopBombOwnerId or (args and args.CoopBombOwnerId)
    if not id and debug and debug.getlocal and debug.getinfo then
        for level = 3, 14 do
            if not debug.getinfo(level, "f") then break end
            for index = 1, 16 do
                local name, value = debug.getlocal(level, index)
                if not name then break end
                if type(value) == "table" and value.name == "GunBombUnit"
                    and value.triggeredById == enemy.ObjectId then id = value.SpawnedById break end
            end
            if id then break end
        end
    end
    local mine, peer = MyHero(), CurrentRun and rawget(CurrentRun, "Hero2")
    if mine and id == mine.ObjectId then return mine end
    if peer and id == peer.ObjectId then return peer end
end

function Buddy.DropRemoteGunBomb(context, record)
    local enemy = record.enemy
    if enemy then
        if record.owner and record.owner.WeaponSpawns and record.owner.WeaponSpawns[enemy.ObjectId] == enemy then
            record.owner.WeaponSpawns[enemy.ObjectId] = nil
        end
        if CurrentRun == context.run and CurrentRun.CurrentRoom == context.room
            and ActiveEnemies and ActiveEnemies[enemy.ObjectId] == enemy then
            enemy.IsDead = true
            if IsPlaced(enemy.ObjectId) then Destroy({ Id = enemy.ObjectId }) end
            ActiveEnemies[enemy.ObjectId] = nil
        end
        context.remoteById[enemy.ObjectId] = nil
        record.enemy = nil
    end
end

function Buddy.RetireGunBombCopies(context)
    if context and next(context.remote or {}) then
        Buddy.retiredGunBombCopies = Buddy.retiredGunBombCopies or {}
        Buddy.retiredGunBombCopies[#Buddy.retiredGunBombCopies + 1] = {
            run = context.run, room = context.room, remote = context.remote, remoteById = context.remoteById }
    end
end

function Buddy.GunBombContext()
    local run, mine = CurrentRun, MyHero()
    local room = run and run.CurrentRoom
    local context = Buddy.gunBombs
    if not room or not mine then return nil end
    if not context or context.run ~= run or context.room ~= room or context.mine ~= mine then
        Buddy.RetireGunBombCopies(context)
        Buddy.gunBombToken = (Buddy.gunBombToken or 0) + 1
        context = { run = run, room = room, mine = mine, owned = {}, ownedById = {}, nextId = 0,
            remote = {}, remoteById = {}, token = Buddy.gunBombToken, revision = 0, requests = {}, fuseRequests = {} }
        Buddy.gunBombs = context
    end
    local role, peer = Role(), roomSync.peerVM
    if context.role ~= role or context.peer ~= peer then
        Buddy.RetireGunBombCopies(context)
        Buddy.gunBombToken = (Buddy.gunBombToken or 0) + 1
        context.token, context.peerToken = Buddy.gunBombToken, nil
        context.remote, context.remoteById, context.requests, context.fuseRequests = {}, {}, {}, {}
        context.received, context.inRevision, context.requestAt, context.sentAt = nil, nil, nil, nil
        context.role, context.peer = role, peer
    end
    return context
end

function Buddy.GunBombRecord(enemy)
    local context = Buddy.gunBombs
    if not enemy or not context or CurrentRun ~= context.run or CurrentRun.CurrentRoom ~= context.room then return nil end
    local record = context.ownedById[enemy.ObjectId] or context.remoteById[enemy.ObjectId]
    if record and record.enemy == enemy then return record end
end

function Buddy.RejectUnknownGunBomb(enemy)
    if not enemy or enemy.CoopBombRejected then return end
    enemy.CoopBombRejected, enemy.IsDead = true, true
    Buddy.unknownGunBombs = (Buddy.unknownGunBombs or 0) + 1
    if Buddy.unknownGunBombs <= 3 or Buddy.unknownGunBombs % 100 == 0 then
        NetLog("bombs: rejected a GunBombUnit without a current player owner (" .. tostring(enemy.ObjectId) .. ")")
    end
    local attached = ActiveEnemies and ActiveEnemies[enemy.ObjectId]
    if enemy.Name == "GunBombUnit" and (not attached or attached == enemy) and IsPlaced(enemy.ObjectId) then Destroy({ Id = enemy.ObjectId }) end
    if ActiveEnemies and ActiveEnemies[enemy.ObjectId] == enemy then ActiveEnemies[enemy.ObjectId] = nil end
end

function Buddy.RegisterOwnedGunBomb(context, enemy)
    local record = context.ownedById[enemy.ObjectId]
    if not record or record.enemy ~= enemy then
        context.nextId = context.nextId + 1
        record = { serial = context.nextId, enemy = enemy, owner = context.mine, context = context }
        context.owned[record.serial], context.ownedById[enemy.ObjectId] = record, record
    end
    enemy.CoopBombOwnerId, enemy.CoopBombSerial, enemy.CoopBombRemote = context.mine.ObjectId, record.serial, nil
    local at = GetLocation({ Id = enemy.ObjectId })
    if at then record.x, record.y = at.X, at.Y end
    return record
end

function Buddy.BeforeGunBombSetup(enemy, run, args)
    if not enemy or enemy.Name ~= "GunBombUnit" or (Role() ~= "host" and Role() ~= "client") then return false end
    local context = Buddy.GunBombContext()
    if not context then return false end
    local owner, remote = Buddy.GunBombSpawnOwner(enemy, args)
    if not owner then Buddy.RejectUnknownGunBomb(enemy) return true end
    if remote then
        if remote.enemy and ActiveEnemies and ActiveEnemies[enemy.ObjectId] == remote.enemy then return true end
        remote.enemy, remote.owner = enemy, owner
        context.remoteById[enemy.ObjectId] = remote
        enemy.CoopBombOwnerId, enemy.CoopBombSerial, enemy.CoopBombRemote = owner.ObjectId, remote.serial, true
    elseif owner ~= context.mine then
        -- Replayed lob projectiles keep their ordinary flight/impact. The
        -- authoritative orb snapshot creates the one passive Lua/native unit.
        -- Suppress this duplicate before SetupEnemyObject changes statistics.
        enemy.IsDead = true
        if IsPlaced(enemy.ObjectId) then Destroy({ Id = enemy.ObjectId }) end
        return true
    else
        Buddy.RegisterOwnedGunBomb(context, enemy)
    end
    return false
end

function Buddy.RequestGunBombFuse(record)
    local context = Buddy.GunBombContext()
    if context and record.context == context and context.remote[record.serial] == record
        and (record.phase == "A" or record.phase == "F") then
        context.fuseRequests[record.serial] = { at = _worldTime or 0 }
    end
end

function Buddy.NoteGunBombFuse(record, enemy)
    if not enemy.FuseActivated and not enemy.IsDead then
        -- Stock ActivateFusePresentation waits 0.05 before the fuse timer is
        -- entered. FusedBombs gets its exact deadline only after that wait.
        record.fuseDeadline = (_worldTime or 0) + math.max(0, tonumber(enemy.FuseDuration) or 0) + 0.05
    end
end

function Buddy.InstallGunBombs()
    if Buddy.realGunBombSetup or not SetUpGunBombImmolation or not GunBombDetonate or not ActivateLuciferFuse then return end
    Buddy.realGunBombSetup, Buddy.realGunBombDetonate, Buddy.realGunBombFuse = SetUpGunBombImmolation, GunBombDetonate, ActivateLuciferFuse
    SetUpGunBombImmolation = function(enemy, run, args)
        local context = Buddy.GunBombContext()
        local record = Buddy.GunBombRecord(enemy)
        if context and (context.role == "host" or context.role == "client") and not record then Buddy.RejectUnknownGunBomb(enemy) return end
        if not context or not record then return Buddy.realGunBombSetup(enemy, run, args) end
        local owner = record.owner
        owner.WeaponSpawns = owner.WeaponSpawns or {}
        owner.WeaponSpawns[enemy.ObjectId] = enemy
        if owner ~= context.mine then return end
        local graphic = false
        for _, trait in pairs(owner.Traits or {}) do if trait.Slot == "Secondary" then graphic = true break end end
        if not graphic then SetAnimation({ Name = "LuciferBomb", DestinationId = enemy.ObjectId }) end
        while CurrentRun == context.run and CurrentRun.CurrentRoom == context.room and not enemy.IsDead and IsPlaced(enemy.ObjectId) do
            FireWeaponFromUnit({ Weapon = "GunBombImmolation", Id = owner.ObjectId, DestinationId = enemy.ObjectId, FireFromTarget = true })
            wait((EnemyData[enemy.Name] or {}).ImmolationInterval or 0.5, RoomThreadName)
        end
    end
    GunBombDetonate = function(enemy)
        local record = Buddy.GunBombRecord(enemy)
        local context = Buddy.GunBombContext()
        if context and (context.role == "host" or context.role == "client") and not record then Buddy.RejectUnknownGunBomb(enemy) return end
        if not context or not record then return Buddy.realGunBombDetonate(enemy) end
        if record.owner ~= context.mine or record.context ~= context then return end
        if record.detonated then return end
        record.detonated = true
        FireWeaponFromUnit({ Weapon = "GunBombWeapon", Id = record.owner.ObjectId, DestinationId = enemy.ObjectId, FireFromTarget = true })
        thread(MarkObjectiveComplete, "GunGrenadeLuciferBlast")
    end
    ActivateLuciferFuse = function(enemy, ...)
        local record = Buddy.GunBombRecord(enemy)
        local context = Buddy.GunBombContext()
        if context and (context.role == "host" or context.role == "client") and not record then Buddy.RejectUnknownGunBomb(enemy) return end
        if record and context and record.owner ~= context.mine then Buddy.RequestGunBombFuse(record) return end
        if record and context and record.context == context then Buddy.NoteGunBombFuse(record, enemy) end
        return Buddy.realGunBombFuse(enemy, ...)
    end
end

function Buddy.OnGunBombs(message)
    local token, scope = message:match("^GBQ1 (%d+) (%S+)$")
    local context = Buddy.GunBombContext()
    if not context or (context.role ~= "host" and context.role ~= "client") then return message:match("^GB[QAF]1 ") ~= nil end
    if token then
        token = tonumber(token)
        if context and scope == roomSync.ActivityScope() and token > 0 and token < 9007199254740991
            and (not context.peerToken or token >= context.peerToken) then context.peerToken = token end
        return true
    end
    local serial
    token, scope, serial = message:match("^GBF1 (%d+) (%S+) (%d+)$")
    if token then
        if context and tonumber(token) == context.peerToken and scope == roomSync.ActivityScope() then context.requests[tonumber(serial)] = true end
        return true
    end
    local revision, payload
    token, scope, revision, payload = message:match("^GBA1 (%d+) (%S+) (%d+) (%S+)$")
    if not token then return false end
    revision = tonumber(revision)
    if not context or tonumber(token) ~= context.token or scope ~= roomSync.ActivityScope()
        or revision >= 9007199254740991 or (context.inRevision and revision <= context.inRevision) or #payload > 32768 then return true end
    local rows, count = {}, 0
    if payload ~= "-" then
        if payload:sub(1,1) == ";" or payload:sub(-1) == ";" or payload:find(";;",1,true) then return true end
        for row in payload:gmatch("[^;]+") do
            local key, phase, x, y, duration, animation = row:match("^(%d+),([AFDX]),(-?%d+),(-?%d+),(%d+),([%w_./%-]+)$")
            key, x, y, duration = tonumber(key), tonumber(x), tonumber(y), tonumber(duration)
            if not key or key <= 0 or key >= 9007199254740991 or rows[key] or math.abs(x) > 1000000000
                or math.abs(y) > 1000000000 or duration > 10000 or #animation > 128 then return true end
            count = count + 1
            if count > 256 then return true end
            rows[key] = { serial = key, phase = phase, x = x / 1000, y = y / 1000, duration = duration / 1000, animation = animation }
        end
        if count == 0 then return true end
    end
    context.inRevision, context.received = revision, rows
    return true
end

function Buddy.MakeRemoteGunBomb(context, record)
    local owner = CurrentRun and rawget(CurrentRun, "Hero2")
    if not owner or not owner.ObjectId or not IsPlaced(owner.ObjectId) then return nil end
    local target = SpawnObstacle({ Name = "InvisibleTarget", Group = "Scripting", LocationX = record.x, LocationY = record.y })
    context.creating = record
    record.owner, record.context = owner, context
    local ok, id = pcall(SpawnUnit, { Name = "GunBombUnit", Group = "EnemyTeam", DestinationId = target })
    context.creating = nil
    Destroy({ Id = target })
    if not ok or not id or not IsPlaced(id) then return nil end
    context.remoteById[id] = record
    if not record.enemy then
        local enemy = DeepCopyTable(EnemyData.GunBombUnit)
        enemy.Name, enemy.ObjectId, enemy.CoopBombOwnerId, enemy.CoopBombSerial, enemy.CoopBombRemote = "GunBombUnit", id, owner.ObjectId, record.serial, true
        SetupEnemyObject(enemy, CurrentRun, { CoopBombOwnerId = owner.ObjectId })
        record.enemy = ActiveEnemies[id] or enemy
    end
    return record.enemy
end

function Buddy.GunBombPowerTarget(key, args, weapon)
    local serial = key and key:match("^@GB(%d+)$")
    if not serial then return nil, false end
    local context = Buddy.GunBombContext()
    if not context or args.CoopBombToken ~= context.token or args.CoopBombScope ~= roomSync.ActivityScope() then return nil, true, true end
    local record = context.remote[tonumber(serial)]
    if not record then return nil, true end
    if record.phase == "X" or (weapon == "GunBombImmolation" and (record.phase == "D" or record.deadAt or record.blastSerial)) then return nil, true, true end
    if weapon == "GunBombWeapon" and (record.renderedAt or (record.blastSerial and Buddy.IncomingActions().done[record.blastSerial])) then return nil, true, true end
    local enemy = record.enemy
    if not enemy and record.phase == "D" then enemy = Buddy.MakeRemoteGunBomb(context, record) end
    if not enemy or not IsPlaced(enemy.ObjectId) then return nil, true end
    return enemy, true, false, record
end

function Buddy.PumpGunBombs()
    Buddy.InstallGunBombs()
    local context = Buddy.GunBombContext()
    for _, retired in ipairs(Buddy.retiredGunBombCopies or {}) do
        for _, record in pairs(retired.remote) do Buddy.DropRemoteGunBomb(retired, record) end
    end
    Buddy.retiredGunBombCopies = nil
    if not context then return end
    local now = _worldTime or 0
    local rows = context.received
    context.received = nil
    if rows then
        for serial, incoming in pairs(rows) do
            local record = context.remote[serial] or { serial = serial, context = context }
            context.remote[serial] = record
            -- O actions and state snapshots may arrive in different orders.
            -- An orb key cannot become alive again after an actual detonation
            -- or a tombstone; a later native spawn gets a new source serial.
            if (record.terminal or record.blastSerial) and (incoming.phase == "A" or incoming.phase == "F") then
                incoming.phase = record.phase == "X" and "X" or "D"
            end
            for key, value in pairs(incoming) do record[key] = value end
            if record.phase == "D" or record.phase == "X" then record.terminal = true end
            if record.phase == "A" or record.phase == "F" then
                record.deadAt = nil
                local enemy = record.enemy or Buddy.MakeRemoteGunBomb(context, record)
                if enemy then
                    local at = GetLocation({ Id = enemy.ObjectId })
                    if at and math.abs(record.x-at.X)+math.abs(record.y-at.Y) > 0.1 then
                        Teleport({ Id = enemy.ObjectId, DestinationId = enemy.ObjectId,
                            OffsetX = record.x-at.X, OffsetY = record.y-at.Y, CoopNetEcho = true })
                    end
                    if record.animation ~= "-" and record.appliedAnimation ~= record.animation then
                        SetAnimation({ Name = record.animation, DestinationId = enemy.ObjectId, CoopNetEcho = true })
                        record.appliedAnimation = record.animation
                    end
                    if record.phase == "F" and not enemy.FuseActivated then
                        enemy.FuseActivated = true
                        local visual = ShallowCopyTable(enemy)
                        visual.FuseDuration = math.max(0, record.duration - 0.05)
                        thread(ActivateFusePresentation, visual)
                    end
                end
            elseif record.phase == "X" then Buddy.DropRemoteGunBomb(context, record)
            else record.deadAt = record.deadAt or now end
        end
        for serial, record in pairs(context.remote) do
            if not rows[serial] then Buddy.DropRemoteGunBomb(context, record) context.remote[serial] = nil end
        end
    end
    for _, record in pairs(context.remote) do
        if record.deadAt then
            local done = record.blastSerial and Buddy.IncomingActions().done[record.blastSerial]
            if done and not record.renderedAt then record.renderedAt = now end
            if (record.renderedAt and now - record.renderedAt > 0.1) or now - record.deadAt > 1.5 then Buddy.DropRemoteGunBomb(context, record) end
        end
    end
    for _, enemy in pairs(context.mine.WeaponSpawns or {}) do
        if enemy.Name == "GunBombUnit" and not enemy.IsDead and IsPlaced(enemy.ObjectId) then Buddy.RegisterOwnedGunBomb(context, enemy) end
    end
    for serial in pairs(context.requests) do
        local record = context.owned[serial]
        if record and not record.enemy.IsDead and IsPlaced(record.enemy.ObjectId) and not record.enemy.FuseActivated then thread(ActivateLuciferFuse, record.enemy) end
    end
    context.requests = {}
    if context.role ~= "host" and context.role ~= "client" then return end
    if not context.requestAt or now < context.requestAt or now - context.requestAt >= 0.5 then
        NetSend("GBQ1 " .. context.token .. " " .. roomSync.ActivityScope()) context.requestAt = now
    end
    for serial, request in pairs(context.fuseRequests) do
        local remote = context.remote[serial]
        if not remote or remote.phase ~= "A" or now - request.at > 1.5 then context.fuseRequests[serial] = nil
        elseif not request.sentAt or now - request.sentAt >= 0.1 then
            NetSend("GBF1 " .. context.token .. " " .. roomSync.ActivityScope() .. " " .. serial) request.sentAt = now
        end
    end
    if not context.peerToken or (context.sentAt and now >= context.sentAt and now - context.sentAt < 0.1) then return end
    context.sentAt, context.revision = now, context.revision + 1
    local payload = {}
    for serial, record in pairs(context.owned) do
        local enemy = record.enemy
        local alive = not enemy.IsDead and IsPlaced(enemy.ObjectId)
        if alive then
            local at = GetLocation({ Id = enemy.ObjectId })
            if at then record.x, record.y = at.X, at.Y end
            local animation = GetAnimationName and GetAnimationName({ Id = enemy.ObjectId })
            if type(animation) == "string" and animation:match("^[%w_./%-]+$") and #animation <= 128 then record.animation = animation end
            record.phase, record.duration = enemy.FuseActivated and "F" or "A", math.max(0, (record.fuseDeadline or now) - now)
            if enemy.FuseActivated then
                for deadline, bomb in pairs(context.room.FusedBombs or {}) do
                    if bomb == enemy and type(deadline) == "number" then record.duration = math.max(0, deadline - now) break end
                end
            end
        else
            record.deadAt, record.phase = record.deadAt or now, record.detonated and "D" or "X"
        end
        if record.deadAt and now - record.deadAt > 3 then
            context.owned[serial], context.ownedById[enemy.ObjectId] = nil, nil
            if context.mine.WeaponSpawns and context.mine.WeaponSpawns[enemy.ObjectId] == enemy then context.mine.WeaponSpawns[enemy.ObjectId] = nil end
        elseif record.x and record.y then
            payload[#payload + 1] = string.format("%d,%s,%d,%d,%d,%s", serial, record.phase,
                math.floor(record.x * 1000 + 0.5), math.floor(record.y * 1000 + 0.5),
                math.floor(math.min(10, record.duration or 0) * 1000 + 0.5), record.animation or "-")
        end
    end
    NetSend(string.format("GBA1 %d %s %d %s", context.peerToken, roomSync.ActivityScope(), context.revision, #payload > 0 and table.concat(payload, ";") or "-"))
end

local spawnHook = { installed = false, real = nil }

local function InstallEnemyKeys()
    if spawnHook.installed or SetupEnemyObject == nil then
        return
    end

    spawnHook.installed = true
    spawnHook.real = SetupEnemyObject

    SetupEnemyObject = function(newEnemy, currentRun, args)
        if Buddy.BeforeGunBombSetup(newEnemy, currentRun, args) then return end
        Buddy.EnemyAimContext()
        local result = spawnHook.real(newEnemy, currentRun, args)
        if Role()=="host" and newEnemy then link:scale(newEnemy) end

        -- Только враги. Этой же функцией игра заводит NPC Дома и забега и союзника
        -- Танатоса; различает их она полем `DamageType` (`Enemy` у врагов и
        -- боссов, `Neutral` у NPC - база `IsNeutral`, `EnemyData.lua:4-6`,
        -- `Ally` у Танатоса). NPC - личный сюжет каждой копии: замерено 27.09,
        -- хозяин прислал в Дом свою Никту, у второй она не активна, и мод поднял
        -- её с `RequiredKill` (findings/нпс-хозяина-в-доме-второй.md).
        if newEnemy ~= nil and newEnemy.ObjectId ~= nil and newEnemy.Name ~= nil
            and (newEnemy.DamageType == "Enemy" or newEnemy.ToggleTrap or newEnemy.FuseDuration ~= nil)
            and newEnemy.Name ~= "GunBombUnit" and CurrentDeathAreaRoom == nil then
            -- Ключ назначает ХОЗЯИН и сообщает его второй копии.
            --
            -- Раньше каждая копия считала сама: «комната/имя/порядковый номер»,
            -- в расчёте на одинаковый порядок спавна. Порядок расходится.
            -- Замерено в живом бою: у клиента 30 строк `no local match`, а на
            -- пятидесятом выстреле хост говорит `LightRanged/3`, клиент играет
            -- `LightRanged/1` - событие уходит не тому врагу. Отсюда и «стреляют
            -- трое, а у хоста один», и разные направления снарядов.
            --
            -- Теперь номер даёт только хозяин, а вторая копия ищет СВОЕГО врага
            -- по имени и месту: того, кто ещё без ключа и ближе всех к
            -- присланной точке. Порядок спавна перестаёт что-либо значить.
            if Role() == "client" then
                -- Тот же юнит, новая таблица: игра заводит уже поднятого врага
                -- заново (`SetupPreActivatedEnemies`, сюжетные сцены) - ключ
                -- хозяина переезжает на новую таблицу вместе со здоровьем, иначе
                -- урон и смерть идут в брошенную.
                local key = enemyKey[newEnemy.ObjectId]
                local old = key ~= nil and enemyByKey[key] or nil
                if old ~= nil and old ~= newEnemy then
                    newEnemy.MaxHealth = old.MaxHealth
                    newEnemy.Health = old.Health
                    newEnemy.CannotDieFromDamage = old.CannotDieFromDamage
                    enemyByKey[key] = newEnemy
                    NetLog("enemies: " .. key .. " was set up again by the game, the key follows the new table (" ..
                        tostring(newEnemy.Health) .. "/" .. tostring(newEnemy.MaxHealth) .. ")")
                    return result
                end
                enemyWaiting[#enemyWaiting + 1] = newEnemy
                return result
            end

            local nth = (SpawnRecord ~= nil and SpawnRecord[newEnemy.Name]) or 0
            local prior=enemyKey[newEnemy.ObjectId]
            local previous=prior and enemyByKey[prior]
            local priorName=prior and string.match(prior,"^[^/]+/([^/]+)/")
            local key = previous and not previous.IsDead and priorName==newEnemy.Name and prior
                or tostring(CurrentRoomName()) .. "/" .. tostring(newEnemy.Name) .. "/" .. tostring(nth)
            if prior and prior~=key then
                enemyByKey[prior]=nil
                if previous and not previous.IsBoss and previous.Phases==nil then NetSend("K " .. prior) end
            end
            -- Reinitializing a live map unit replaces its Lua table, not its
            -- network identity. One object must never occupy two roster keys.
            if enemyByKey[key] and enemyByKey[key].ObjectId~=newEnemy.ObjectId then
                repeat
                    nth=nth+1
                    key=CurrentRoomName().."/"..newEnemy.Name.."/"..nth
                until not enemyByKey[key]
            end
            enemyKey[newEnemy.ObjectId] = key
            enemyByKey[key] = newEnemy
            Buddy.ApplyWorldDeathWeapons(newEnemy)

            local at = GetLocation({ Id = newEnemy.ObjectId })
            if at ~= nil and type(at.X) == "number" then
                NetSend(string.format("S %s %s %d %d %d %d", key, tostring(newEnemy.Name),
                    math.floor(at.X), math.floor(at.Y), math.floor(tonumber(newEnemy.Health) or 0),
                    math.floor(tonumber(newEnemy.MaxHealth) or 0)))

                -- Счётчик отправленных приказов на подъём: без него не отличить
                -- «хозяин не послал» от «вторая копия не подняла», а в логе было
                -- видно только второе - строки `no local match` из потока
                -- позиций, и ни одной про сам приказ.
                -- Счётчик живёт в enemyKeyStats, а не в enemyStats: та таблица
                -- объявлена НИЖЕ по файлу, и здесь её имя читается как
                -- глобальное, то есть nil. Первый заход именно так и вышел:
                -- приказ уходил (вторая копия его получала и врага поднимала),
                -- а следующая же строка падала, и в логе хозяина стоял ноль.
                enemyKeyStats.sent = (enemyKeyStats.sent or 0) + 1
                if enemyKeyStats.sent <= 20 or enemyKeyStats.sent % 20 == 0 then
                    NetLog("enemies: told the partner to raise " .. key .. " (" .. tostring(enemyKeyStats.sent) .. ")")
                end
            end
        end

        return result
    end

    NetLog("enemies: spawn hook installed")
end

-- Своего героя игра выбирает ПЕРВЫМ телом из списка - и берёт нашего соседа.
--
-- `SetupHeroObject` (RoomManager.lua:2239-2243) делает буквально это:
--     local heroIds = GetIdsByType({ Name = "_PlayerUnit" })
--     currentRun.Hero.ObjectId = heroIds[1]
-- Наш сосед - такой же `_PlayerUnit`, и если он стоит в комнате к этому мигу,
-- первым в списке может оказаться он. Замерено на второй машине 08.09.2026:
--     RAW units: 1000001 40000 | rawHero=1000001 Hero2=1000001 room=A_Combat01
-- то есть тело карты (40000) живо, а игра считает своим героем нашего соседа:
-- камера, ввод, урон и весь отчёт после этого идут не по тому телу.
--
-- Снятие соседа перед сменой карты (обёртка `LeaveRoom` ниже) закрывало только
-- один путь из трёх: `SetupHeroObject` зовётся ещё из `StartRoom`
-- (RoomManager.lua:1955, вход со слота и повторная сборка комнаты) и из
-- `DeathLoop.lua:242` (смерть). Поэтому чинится сама точка выбора: перед ней
-- соседа нет никогда, после неё `Buddy.Ensure` поднимает его заново тем же
-- штатным `SpawnUnit`. Разбор - findings/выбор-героя-картой.md.
--
-- Состояние живёт в таблице `spawnHook`, а функция - в `Buddy`: в этом файле
-- 200 верхнеуровневых `local` на всю программу, и семь лишних объявлений уже
-- один раз уронили разбор целиком (findings/предел-локальных-в-init.md).
function Buddy.InstallHeroPick()
    if spawnHook.heroReal ~= nil or SetupHeroObject == nil then
        return
    end

    spawnHook.heroReal = SetupHeroObject

    SetupHeroObject = function(currentRun, applyLuaUpgrades, ...)
        -- Соседа НЕ убиваем: `Destroy` отложен до конца кадра, и список тел
        -- внутри вызова всё равно отдавал снятое тело первым. Замерено:
        --     buddy: taken out before the game picks its hero (1000001)
        --     RAW units: 1000002 40000 | rawHero=1000001
        -- то есть игра записала себе id уже мёртвого тела, а живого героя
        -- карты (40000) не взяла вовсе.
        --
        -- Поэтому на время ОДНОГО вызова подменяется сам источник списка:
        -- `GetIdsByType({ Name = "_PlayerUnit" })` отдаёт всё, кроме нашего
        -- соседа. Игра выбирает единственное оставшееся тело - своё, - а
        -- сосед продолжает жить и не мигает на экране.
        local skip = Buddy.Id
        local realIds = GetIdsByType

        if skip ~= nil then
            GetIdsByType = function(args)
                local ids = realIds(args)

                if args ~= nil and args.Name == "_PlayerUnit" and ids ~= nil then
                    local kept = {}
                    for _, id in ipairs(ids) do
                        if id ~= skip then
                            kept[#kept + 1] = id
                        end
                    end
                    return kept
                end

                return ids
            end
        end

        local ok, result = pcall(spawnHook.heroReal, currentRun, applyLuaUpgrades, ...)
        GetIdsByType = realIds

        if skip ~= nil then
            local picked = currentRun ~= nil and currentRun.Hero ~= nil and currentRun.Hero.ObjectId or nil
            spawnHook.heroPicks = (spawnHook.heroPicks or 0) + 1
            if spawnHook.heroPicks <= 5 or spawnHook.heroPicks % 20 == 0 then
                NetLog("buddy: the game picked hero " .. tostring(picked) ..
                    ", partner " .. tostring(skip) .. " kept out of the list")
            end
        end

        if not ok then
            NetLog("buddy: hero pick failed " .. tostring(result))
            return nil
        end

        return result
    end

    NetLog("buddy: hero pick guard installed")
end

-- Состав боя должен разыграться одинаково на обеих копиях.
--
-- Замерено: комната и сид у копий уже совпадают (`next=280242` у обеих), и сам
-- генератор детерминирован - после `RandomSynchronize(5)` обе дают 750, 568,
-- 944. А состав волны при этом расходился: у хоста [HeavyMelee, HeavyMelee], у
-- клиента [SimpleMelee], и поток врагов упирался в 572 промаха по ключу.
--
-- Причина не в сиде, а в числе бросков ДО волны: к моменту `StartEncounter`
-- каждая копия потратила своё количество случайных чисел, и волна берётся с
-- разной точки последовательности.
--
-- Поэтому перед боем обе копии переставляют генератор на общее смещение. Игра
-- сама так делает там, где нужен одинаковый результат (`RoomManager.lua:2833`,
-- `RunManager.lua:1599`, `TraitScripts.lua:2302`), и смещение берётся из того
-- же общего числа - глубины забега, которая у копий совпадает.
-- Всё про перехват боя в одной таблице: предел Lua - 200 локальных на файл.
-- Сама таблица объявлена выше, у ForgetEnemies, которая ею пользуется.

-- КОНЕЦ БОЯ объявляет хозяин. Вторая копия его не вычисляет.
--
-- Заказчик: «хост главный шлёт абсолютно всё». Врагов и смерти хозяин слал и
-- раньше, а вот решение «бой окончен» вторая копия принимала сама - и роняла
-- награду посреди боя.
--
-- Как это выходило. Своих волн у неё больше нет (`Encounter.CancelSpawns`),
-- поэтому `HandleEnemySpawns` возвращается сразу, а следующим в списке событий
-- стоит `CheckForAllEnemiesDead` (`EncounterSets.lua:55`). Она ждёт, когда
-- опустеет группа `RequiredKillEnemies` - а та ПУСТА в первый же миг: враги
-- хозяина ещё едут по сети и поднимутся через секунду. Ожидание срабатывает
-- мгновенно, за ним по тому же списку идёт `SpawnRoomReward`
-- (`EncounterSets.lua:57`) - и дар падает, пока хозяин ещё дерётся.
--
-- Теперь у второй копии эта проверка ждёт не свою группу, а пакет `V <комната>`
-- от хозяина. Награда идёт следом за ним, то есть строго после зачистки.
-- Страховка на случай потерянного уведомления о зачистке.
--
-- Замерено: у хозяина спавны исчерпаны (`remaining=0`, волна 2),
-- `RequiredKillEnemies` пуст у обеих копий, живых врагов ноль - а
-- `CheckForAllEnemiesDead` всё равно висит на своём `waitUntil`, и потому
-- `encounter: over` не уходит никогда. Вторая копия честно ждёт пакета
-- (`encounter: waiting for the host to finish RoomSimple01`), двери не
-- раскрываются, и забег стоит на одной комнате девять шагов подряд.
--
-- Уведомление `NotifyOnAllDead` ставится в тот момент, когда группа ещё не
-- пуста; если она опустела не через `Kill` (наш `Destroy`, добивание
-- скриптом), опустошение проходит мимо и ждать уже нечего. Поэтому хозяин
-- смотрит сам: спавнов не осталось, требуемых убийств нет, живых нет - бой
-- окончен.
encounterState.Failsafe = function()
    if Role() ~= "host" or CurrentRun == nil or CurrentRun.CurrentRoom == nil then
        return
    end

    local room = CurrentRun.CurrentRoom
    local encounter = room.Encounter

    -- Бой сундука-испытания - второй бой той же комнаты, и глохнет он так же.
    -- Замерено 07:32: испытание в `A_Combat19` 4 минуты `InProgress`, волна 1 из
    -- 1, живых нет, `AllRequiredKillEnemiesDead` ждёт - а страховка смотрела
    -- только на бой комнаты (уже оконченный) и молчала.
    if (encounter == nil or encounter.Completed or not encounter.InProgress)
        and room.ChallengeEncounter ~= nil and room.ChallengeEncounter.InProgress then
        encounter = room.ChallengeEncounter
    end

    if encounter == nil or encounter.Completed or not encounter.InProgress then
        encounterState.quietFrom = nil
        return
    end

    -- Страховка не решает за игру, что бой кончен, - она будит то ожидание
    -- игры, которое повисло (см. конец функции). Поэтому ей не нужно знать,
    -- на каком шаге бой: разбудить можно только того, кто ждёт.
    --
    -- Прежде она сама ставила бой оконченным при «спавнов не осталось» - и
    -- рвала бой с отложенным началом (Танатос, 06:13:02: `Spawns` ещё нет,
    -- `GetRemainingSpawns` = 0 во вступлении). Первая правка закрыла страховку
    -- до ожидания зачистки - и бой встал между волнами: замерено 07:02-07:23
    -- в `A_Combat16`, волна 2 из 3, живых нет, `HandleEnemySpawns` висел на
    -- ожидании волны (`CheckForEncounterEnemiesDead`, `RoomEvents.lua:541-542`)
    -- двадцать минут.

    -- Мёртвых из списка обязательных снимаем сами.
    --
    -- Игра снимает запись внутри `Kill` (`Combat.lua:3311-3313`), почти в самом
    -- конце функции, а у босса `Kill` до конца не доходит — он уходит в
    -- презентацию смерти и не возвращается. Замерено в живом бою: Мегера убита
    -- обеими копиями (`RUN room=A_Boss01 live=0`, `boss Harpy removed on this
    -- copy`), а у хозяина `REQ Harpy:true:0` и `reqkill=1` — запись висит с
    -- нулевым здоровьем. Пока список не пуст, эта страховка выходит по первому
    -- же элементу, `Completed` не ставится, и двери заперты навсегда:
    -- `ready=0` семьдесят секунд подряд.
    --
    -- Чистим ВСЕХ мёртвых, а не одного босса: оборваться презентацией может
    -- любая смерть. Разбор — `findings/босс-не-закрывает-комнату.md`.
    for id, dead in pairs(RequiredKillEnemies or {}) do
        -- Босс между фазами - не мёртв: на смертельном ударе игра ставит ему
        -- неуязвимость и выходит (`Combat.lua:816-820`), здоровье ему вернёт
        -- его же ИИ. Замерено 28.09 на Аиде: `Hades was dead but still counted,
        -- removed` на 0 hp первой фазы - бой объявлен оконченным, второй фазы
        -- не было, открылся выход на поверхность.
        local between = dead ~= nil and not dead.IsDead and dead.Phases ~= nil
            and (tonumber(dead.CurrentPhase) or 1) < dead.Phases
        if dead ~= nil and not between and (dead.IsDead or (tonumber(dead.Health) or 1) <= 0) then
            RequiredKillEnemies[id] = nil

            if ActiveEnemies ~= nil then
                ActiveEnemies[id] = nil
            end

            if MapState ~= nil and MapState.ActiveObstacles ~= nil then
                MapState.ActiveObstacles[id] = nil
            end

            NetLog("encounter: " .. tostring(dead.Name) .. " was dead but still counted, removed from the kill list")
        end
    end

    for _ in pairs(RequiredKillEnemies or {}) do
        encounterState.quietFrom = nil
        return
    end

    for _, enemy in pairs(ActiveEnemies or {}) do
        if enemy ~= nil and not enemy.IsDead and enemy.Name ~= "Breakable"
            and (tonumber(enemy.Health) or 0) > 0 and enemy.RequiredKill then
            encounterState.quietFrom = nil
            return
        end
    end

    local now = _worldTime or 0

    if encounterState.quietFrom == nil then
        encounterState.quietFrom = now
        return
    end

    if now - encounterState.quietFrom < 3.0 then
        return
    end

    encounterState.quietFrom = nil

    -- Бой отпускаем ИГРОЙ: будим её же ожидание зачистки
    -- (`CheckForAllEnemiesDead` ждёт `AllRequiredKillEnemiesDead`,
    -- `RoomEvents.lua:880-883`; будильник - `notifyExistingWaiters`,
    -- `Main.lua:498`). Дальше игра сама снимает блок таймера, играет конец боя
    -- и выдаёт награду, а наша обёртка шлёт второй `V`.
    --
    -- Прежде здесь ставились `Completed`/`InProgress` мимо игры, и её поток
    -- так и висел: замерено 28.09 на Танатосе - награды в комнате нет, двери
    -- открыл рычаг `exits`, блок `ThanatosEncounter` уехал в две следующие
    -- комнаты (`blocks=ThanatosEncounter` в `A_Shop01` и `A_Combat18`).
    --
    -- Ожиданий зачистки у игры три, и все три глохнут одинаково - враг ушёл не
    -- через `Kill`, и весть «все мертвы» не пришла:
    --   `RequiredEnemyKilled`     - спавн упёрся в предел живых (`RoomEvents.lua:527`);
    --   `AllEncounterEnemiesDead` - конец волны перед следующей (`:541-542, 926-927`);
    --   `AllRequiredKillEnemiesDead` - конец боя (`:880-883`).
    -- Будим того, кто ждёт: `notifyExistingWaiters` никого не будит, если
    -- ждущего нет, поэтому во вступлении и в презентациях страховка безвредна.
    local woke = ""
    for _, event in ipairs({ "RequiredEnemyKilled", "AllEncounterEnemiesDead", "AllRequiredKillEnemiesDead" }) do
        if _eventListeners ~= nil and _eventListeners[event] ~= nil then
            woke = woke .. " " .. event
            notifyExistingWaiters(event)
        end
    end

    if woke ~= "" then
        NetLog("encounter: nothing left to kill in " .. tostring(CurrentRoomName()) .. ", woke the game's own wait:" .. woke)
    end
end

-- Весть о конце боя различает бой комнаты и бой сундука-испытания: у них
-- одна комната, и вторая, дождавшись конца боя комнаты, иначе сочла бы
-- оконченным и испытание, едва начав его.
encounterState.Suffix = function(source)
    local room = CurrentRun ~= nil and CurrentRun.CurrentRoom or nil
    if room ~= nil and source ~= nil and source == room.ChallengeEncounter then
        return "/trove"
    end
    return ""
end

-- Сундук-испытание (Infernal Trove): один бой на двоих, награда у каждой своя.
--
-- Сундук стоит у обеих копий (у каждой свой, `RoomManager.lua:5638-5669`), и
-- открыть его может любая. Бой испытания ведёт хозяин: его волны уходят второй
-- ключами, как волны комнаты. Своих волн у второй нет (`CancelSpawns`), а её
-- испытание стартует вместе с хозяйским - у неё тикает своя цена сундука
-- (`HandleChallengeLootDecay`) и после вести о конце боя она открывает СВОЙ
-- сундук со своей наградой. Открыла вторая - просит хозяина начать (`TW`),
-- открыл хозяин - сообщает второй (`TQ`). Штатный путь начала -
-- `UseChallengeSwitch` (`Interactables.lua:409`).
encounterState.InstallTrove = function()
    if encounterState.troveHook ~= nil or StartChallengeEncounter == nil then
        return
    end

    encounterState.troveHook = StartChallengeEncounter

    StartChallengeEncounter = function(challengeSwitch)
        local room = CurrentRun ~= nil and CurrentRun.CurrentRoom or nil
        local challenge = room ~= nil and room.ChallengeEncounter or nil

        -- Второй раз испытание не начинается: сундук уже отыгран, нажатие - это
        -- открытие награды. Замерено 28.09: бот второй нажал сундук в тот миг,
        -- когда испытание уже кончилось, а `Completed` ещё не встал (его ставит
        -- `StartEncounter` после всех событий, `RoomManager.lua:2557`), и её
        -- испытание началось заново (`opened here, asking the host`, 06:58:26).
        if room ~= nil and room.StartedChallengeEncounter then
            -- `UseChallengeSwitch` уже снял готовность сундука - возвращаем, иначе
            -- открыть награду будет нельзя.
            if challengeSwitch ~= nil then
                challengeSwitch.ReadyToUse = true
            end
            NetLog("trove: the trial here already ran, not starting it again")
            return nil
        end

        if Role() == "client" then
            if challenge ~= nil then
                challenge.CancelSpawns = true
            end
            if not encounterState.troveFromHost then
                NetSend("TW " .. tostring(CurrentRoomName()))
                NetLog("trove: opened here, asking the host to start the trial")
            end
        else
            NetSend("TQ " .. tostring(CurrentRoomName()))
            NetLog("trove: the trial starts here, telling the partner")
        end

        encounterState.troveFromHost = false
        return encounterState.troveHook(challengeSwitch)
    end

    NetLog("trove: trial relay installed")
end

encounterState.OnTrove = function(text)
    local kind, room = string.match(text, "^(T[QW]) (%S+)$")
    if kind == nil then
        return false
    end

    encounterState.troveWant = { kind = kind, room = room }
    return true
end

-- В игровом потоке: открыть свой сундук тем же путём, каким его открывает
-- герой.
encounterState.PumpTrove = function()
    local want = encounterState.troveWant
    if want == nil then
        return
    end
    encounterState.troveWant = nil

    local ours = (want.kind == "TQ" and Role() == "client") or (want.kind == "TW" and Role() ~= "client")
    if not ours or CurrentRun == nil or CurrentRun.CurrentRoom == nil or CurrentRoomName() ~= want.room then
        return
    end

    local room = CurrentRun.CurrentRoom
    local switch = room.ChallengeSwitch
    local challenge = room.ChallengeEncounter

    if switch == nil or challenge == nil or challenge.InProgress or challenge.Completed
        or room.StartedChallengeEncounter then
        NetLog("trove: " .. want.kind .. " for " .. want.room .. ", but the trial here is already going or done")
        return
    end

    encounterState.troveFromHost = Role() == "client"
    NetLog("trove: the " .. (Role() == "client" and "host" or "partner") .. " opened theirs, opening mine")
    thread(UseChallengeSwitch, switch, switch.ObjectId)
end

encounterState.Install = function()
    if encounterState.overHook ~= nil or CheckForAllEnemiesDead == nil then
        return
    end

    encounterState.overHook = CheckForAllEnemiesDead

    CheckForAllEnemiesDead = function(source, args)
        if Role() ~= "client" then
            -- Метка для страховки: бой дошёл до ожидания зачистки, волны
            -- выпущены (`HandleEnemySpawns`/`HandleTimedSpawns` стоят в списке
            -- событий раньше, `EncounterSets.lua:40-165`).
            local waiting = source or (CurrentRun ~= nil and CurrentRun.CurrentRoom ~= nil
                and CurrentRun.CurrentRoom.Encounter) or nil
            if type(waiting) == "table" then
                waiting.CoopAwaitingKills = true
            end

            local result = encounterState.overHook(source, args)
            local room = tostring(CurrentRoomName()) .. encounterState.Suffix(source)

            NetSend("V " .. room)
            NetLog("encounter: over " .. room .. ", told the partner")
            return result
        end

        local room = CurrentRoomName()
        local key = tostring(room) .. encounterState.Suffix(source)
        NetLog("encounter: waiting for the host to finish " .. key)

        -- Потолок по времени: если пакет потеряется, комната не должна встать
        -- навсегда. Пятнадцать минут - заведомо дольше любого боя.
        local waited = 0.0

        -- Ждём с меткой комнаты, как штатная проверка (`waitUntil`, которую
        -- `LeaveRoom` снимает `killWaitUntilThreads`): при уходе из комнаты игра
        -- гасит поток сама (`killTaggedThreads(RoomThreadName)`,
        -- `RoomManager.lua:5051`). Без метки поток переживал комнаты и забеги:
        -- замерено 28.09, `waiting for the host to finish A_Combat08A` в 00:30,
        -- через полчаса `gave up waiting ... A_Combat08A`, следом награда в
        -- чужой комнате `A_PostBoss01` и падение игры второй - `RoomManager.lua:
        -- 2558: attempt to index field 'EncountersCompletedCache'`.
        while encounterState.overRoom ~= key and waited < 900.0 do
            wait(0.1, RoomThreadName)
            waited = waited + 0.1

            if CurrentRoomName() ~= room then
                NetLog("encounter: left " .. tostring(room) .. " while waiting for the host, this wait ends here")
                while true do
                    wait(60.0, RoomThreadName)
                end
            end
        end

        if encounterState.overRoom ~= key then
            NetLog("encounter: gave up waiting for the host in " .. key)
        else
            NetLog("encounter: over " .. key .. ", the host said so")
        end

        -- Конец боя у второй играет ИГРА, как у хозяина: событие зачистки
        -- кладём заранее (`notify` без слушателя хранит его, `Main.lua:490-493`),
        -- и её `CheckForAllEnemiesDead` проходит ожидание сразу, а дальше сама
        -- снимает блок таймера (`RoomEvents.lua:884-887`), гасит яды и лужи,
        -- ставит отметки. Прежде здесь было только `InProgress = false`, и блок
        -- боя жил дальше: замерено 28.09, `blocks=ThanatosEncounter` у второй в
        -- `A_Shop01` и `A_Combat18` после боя с Танатосом.
        notify("AllRequiredKillEnemiesDead")
        return encounterState.overHook(source, args)
    end

    -- Момент появления награды - отдельной строкой.
    --
    -- Иначе «награда падает посреди боя» и «награда падает после боя»
    -- выглядят в логе одинаково: никак. Теперь у обеих копий видно время.
    if SpawnRoomReward ~= nil and encounterState.rewardHook == nil then
        encounterState.rewardHook = SpawnRoomReward

        SpawnRoomReward = function(eventSource, args)
            NetLog("reward: appearing in " .. tostring(CurrentRoomName()))

            -- Всё, что игра создаёт внутри этого вызова, - ЛИЧНАЯ награда
            -- комнаты. Замерено 27.09: хозяин рассылал её второй наравне с
            -- оболами из врагов (`loot: told the partner about
            -- A_Combat02/RoomRewardMoneyDrop/1`), и на экране второй лежала
            -- чужая награда, которую она могла забрать себе - хозяин отдаёт
            -- любой предмет, о котором попросили первым (`loot.OnClaim`).
            -- Контекст принадлежит корутине: чужие выпавшие предметы во время
            -- ожидания выбора не становятся личной наградой этой комнаты.
            -- Track the native yielding reward operation before the item exists.
            local room=CurrentRun.CurrentRoom
            local co=coroutine.running()
            loot.requiredRewardContexts=loot.requiredRewardContexts or setmetatable({}, {__mode="k"})
            local previous=loot.requiredRewardContexts[co]
            loot.requiredRewardContexts[co]=room
            if loot.requiredRewardScope~=room then loot.requiredRewardScope=room loot.requiredRewardCount=0 end
            loot.requiredRewardCount=(loot.requiredRewardCount or 0)+1
            local ok, result = pcall(encounterState.rewardHook, eventSource, args)
            loot.requiredRewardContexts[co]=previous
            if loot.requiredRewardScope==room then loot.requiredRewardCount=math.max(0,loot.requiredRewardCount-1) end

            if not ok then
                NetLog("reward: SpawnRoomReward said " .. tostring(result))
                return nil
            end

            return result
        end
    end

    NetLog("encounter: end-of-fight relay installed")
end

-- Дары богов по кругу: если хозяину выпал этот, второй копии достаётся
-- следующий. Список ровно тот, что игра раздаёт за комнаты.
encounterState.gods = {
    "AphroditeUpgrade", "AresUpgrade", "ArtemisUpgrade", "AthenaUpgrade",
    "DemeterUpgrade", "DionysusUpgrade", "PoseidonUpgrade", "ZeusUpgrade",
}

encounterState.OtherGod = function(loot)
    if loot == nil then
        return nil
    end

    for index, name in ipairs(encounterState.gods) do
        if name == loot then
            local next = encounterState.gods[index % #encounterState.gods + 1]

            if LootData == nil or LootData[next] ~= nil then
                return next
            end

            return nil
        end
    end

    return nil
end

encounterState.OnLoot = function(text)
    local room, loot = string.match(text, "^L (%S+) (%S+)$")
    if room == nil then
        return false
    end

    if Role() ~= "client" then
        return true
    end

    encounterState.hostLoot = encounterState.hostLoot or {}
    encounterState.hostLoot[room] = loot
    return true
end

encounterState.OnOver = function(text)
    local room = string.match(text, "^V (%S+)$")
    if room == nil then
        return false
    end

    if Role() ~= "client" then
        return true
    end

    encounterState.overRoom = room
    NetLog("encounter: the host finished " .. room)
    return true
end

-- Состав волн едет от хозяина именами и количествами.
--
-- На общий сид полагаться нельзя: генератор детерминирован, но число бросков до
-- боя у копий разное, и волны расходятся. Замерено в пятикомнатном забеге - у
-- хоста `A_Combat03 live=0 []`, у клиента `live=7 [Swarmer x5]`.
--
-- Переставлять генератор перед боем тоже нельзя: пробовали, бой переставал
-- спавнить кого-либо вовсе - `completed=true` и ноль врагов у обеих копий.
--
-- Поэтому хозяин просто перечисляет, кого поднимать: `E <комната> имя:сколько,
-- имя:сколько|...`, по секции на волну. Вторая копия подменяет этим свой
-- разыгранный состав. Ни таблиц, ни вложенных структур - значит и реплики по
-- сети не поедут, а именно они роняли клиента на озвучке дара.
local function EncounterLine(encounter)
    if encounter == nil or encounter.SpawnWaves == nil then
        return nil
    end

    local waves = {}

    for _, wave in ipairs(encounter.SpawnWaves) do
        local spawns = {}

        for _, spawn in ipairs(wave.Spawns or {}) do
            if spawn.Name ~= nil then
                -- Считает игра не по TotalCount, а по RemainingSpawns
                -- (`RoomManager.lua:3848` - пока он больше нуля, поднимается
                -- следующий враг; сумма по всем спавнам - `GetRemainingSpawns`,
                -- `RoomManager.lua:3762`). Замерено: имена волн после реле
                -- совпали, а число врагов нет - у хоста
                -- `[HeavyMelee,HeavyMelee]`, у клиента `[HeavyMelee]`. Значит
                -- везти надо именно этот счётчик.
                local left = spawn.RemainingSpawns or spawn.TotalCount or 1
                spawns[#spawns + 1] = tostring(spawn.Name) .. ":" .. tostring(left)
            end
        end

        waves[#waves + 1] = table.concat(spawns, ",")
    end

    if #waves == 0 then
        return nil
    end

    return table.concat(waves, "|")
end

local function ApplyEncounterLine(encounter, line)
    if encounter == nil or encounter.SpawnWaves == nil or line == nil then
        return false
    end

    local index = 0

    for chunk in string.gmatch(line, "[^|]+") do
        index = index + 1
        local wave = encounter.SpawnWaves[index]

        if wave ~= nil then
            local spawns = {}

            for pair in string.gmatch(chunk, "[^,]+") do
                local name, count = string.match(pair, "^(.-):(%d+)$")

                if name ~= nil then
                    -- Кладём число в оба поля: `TotalCount` смотрит подготовка
                    -- волны, `RemainingSpawns` - сам цикл спавна.
                    local left = tonumber(count)
                    spawns[#spawns + 1] = { Name = name, TotalCount = left, RemainingSpawns = left }
                end
            end

            if #spawns > 0 then
                wave.Spawns = spawns
            end
        end
    end

    return index > 0
end

-- Сколько врагов поднимать, решает ХОЗЯИН.
--
-- Описание волны везти бесполезно: в нём стоят единицы, а настоящее число
-- считается уже при подъёме - `CalcTotalSpawns` (`RoomManager.lua`) умножает
-- `TotalCount` на глубину забега, на число пройденных забегов и на множитель от
-- ДАРОВ ГЕРОЯ (`GetTotalHeroTraitValue("SpawnMultiplier")`). Дары и мета у
-- игроков свои - значит и множители свои, и бой расходится тем сильнее, чем
-- дальше забег. Замерено: у хоста `[HeavyMelee,HeavyMelee]`, у клиента
-- `[HeavyMelee]`, а в пакете при этом честно ехало `HeavyMelee:1`.
--
-- Поэтому хозяин считает у себя и присылает готовое число, а вторая копия берёт
-- его вместо своего. Цена: дары, добавляющие врагов, у второго игрока на
-- количество больше не влияют - зато бой на двоих один и тот же.
-- Почему первая попытка повесила игру.
--
-- `CalcTotalSpawns` зовётся не раз на волну, а из `GetRemainingSpawns`
-- (`RoomManager.lua:3762`), который сам крутится в цикле спавна
-- (`RoomEvents.lua:481`: `while GetRemainingSpawns(...) > 0`). Вызовов сотни в
-- секунду, а я слал пакет на каждый - канал захлебнулся, и Lua-насос обеих
-- копий встал: `count relay installed` в логе есть, применений ноль, дальше
-- только строки ввода.
--
-- Теперь число считается и запоминается ОДИН раз на имя врага, пакет уходит
-- только при изменении, а на приёме значение хранится, а не вычерпывается.
local function InstallSpawnCountSync()
    if encounterState.counted or CalcTotalSpawns == nil then
        return
    end

    encounterState.counted = true
    local realCalc = CalcTotalSpawns

    CalcTotalSpawns = function(currentRun, currentRoom, currentEncounter, spawnInfo, ...)
        local name = spawnInfo ~= nil and spawnInfo.Name or nil

        if name == nil then
            return realCalc(currentRun, currentRoom, currentEncounter, spawnInfo, ...)
        end

        if Role() == "client" then
            local known = encounterState.counts[name]

            if known ~= nil then
                return known
            end
        end

        local result = realCalc(currentRun, currentRoom, currentEncounter, spawnInfo, ...)

        if Role() == "host" then
            local value = math.floor(result or 0)

            if encounterState.counts[name] ~= value then
                encounterState.counts[name] = value
                NetSend(string.format("C %s %d", name, value))
                NetLog("spawns: " .. tostring(name) .. " x" .. tostring(value))
            end
        end

        return result
    end

    NetLog("spawns: count relay installed")
end

local function OnSpawnCountMessage(text)
    local name, count = string.match(text, "^C (%S+) (%d+)$")
    if name == nil then
        return false
    end

    if Role() ~= "client" then
        return true
    end

    -- Хранится одно число на имя, а не очередь: расчёт спрашивают сотни раз за
    -- бой, и вычерпывание по одному оставляло бы вторую копию без ответа почти
    -- всегда.
    local value = tonumber(count)

    if encounterState.counts[name] ~= value then
        encounterState.counts[name] = value
        NetLog("spawns: host says " .. name .. " x" .. tostring(value))
    end

    return true
end

-- Запись для дефекта 31 отдельно от пересылки волн (та не ставится): бой со
-- сложностью, но без волн, роняет игру в `RoomManager.lua:2512`. Замерено
-- 29.09 18:17:21 у второй с мечом - кто зовёт, неизвестно. Вызов идёт в игру
-- как есть; пишется имя боя и стек.
function encounterState.InstallNoWavesTrace()
    if encounterState.traceHooked or StartEncounter == nil then
        return
    end
    encounterState.traceHooked = true
    local real = StartEncounter
    StartEncounter = function(currentRun, currentRoom, encounter, ...)
        -- Бой комнаты, из которой уже ушли, не начинается.
        --
        -- `StartRoom` (`RoomManager.lua:1894-2105`) идёт потоком: вход,
        -- ожидание точки начала боя, потом `StartEncounter`. Один игрок из
        -- комнаты раньше не уйдёт, а вторую уводит хозяин - и поток старой
        -- комнаты доходит до боя уже на новой карте: 29.09 21:08:42 у второй
        -- `NO WAVES OpeningGenerated in RoomOpening` в `A_Combat02`, падение
        -- `RoomManager.lua:2512` (31). Снять ожидание при уходе мало (18:31) -
        -- поток мог ещё не дойти до него. Бой зовётся с таблицей своей комнаты:
        -- не текущая - значит, чужая.
        if currentRun ~= nil and currentRoom ~= nil and currentRun.CurrentRoom ~= nil
            and currentRoom ~= currentRun.CurrentRoom then
            NetLog("encounter: " .. tostring(encounter and encounter.Name) .. " of " .. tostring(currentRoom.Name) ..
                " is not started - we are in " .. tostring(currentRun.CurrentRoom.Name) .. " now")
            return
        end
        if encounter ~= nil and encounter.SpawnWaves == nil and encounter.DifficultyRating ~= nil
            and encounter.EncounterType == "Default" then
            NetLog("encounter: NO WAVES " .. tostring(encounter.Name) .. " in " ..
                tostring(currentRoom ~= nil and currentRoom.Name) .. " generated=" .. tostring(encounter.Generated) ..
                " room encounter=" .. tostring(currentRoom ~= nil and encounter == currentRoom.Encounter) ..
                " " .. string.gsub(debug.traceback("", 2), "\n", " | "))
        end
        return real(currentRun, currentRoom, encounter, ...)
    end
    NetLog("encounter: no-waves trace installed")
end

local function InstallEncounterSync()
    if encounterState.hooked or StartEncounter == nil then
        return
    end

    encounterState.hooked = true
    encounterState.real = StartEncounter

    StartEncounter = function(currentRun, currentRoom, encounter, ...)
        local room = currentRoom ~= nil and currentRoom.Name or CurrentRoomName()

        -- Запись для дефекта 31: 28.09 10:12:35 хозяин упал в
        -- `RoomManager.lua:2512` - бой со сложностью, но без волн. Кто зовёт -
        -- не установлено, логи того запуска перезаписаны. Здесь только запись
        -- стека; вызов идёт в игру как есть.
        if encounter ~= nil and encounter.SpawnWaves == nil and encounter.DifficultyRating ~= nil
            and encounter.EncounterType == "Default" and debug ~= nil and debug.traceback ~= nil then
            NetLog("encounter: NO WAVES " .. tostring(encounter.Name) .. " in " .. tostring(room) ..
                " room encounter=" .. tostring(currentRoom ~= nil and encounter == currentRoom.Encounter) ..
                " challenge=" .. tostring(currentRoom ~= nil and encounter == currentRoom.ChallengeEncounter) ..
                " " .. string.gsub(debug.traceback("", 2), "\n", " | "))
        end

        if Role() == "host" then
            local line = EncounterLine(encounter)

            if line ~= nil then
                NetSend("E " .. tostring(room) .. " " .. line)
                NetLog("encounter: sent waves for " .. tostring(room) .. " - " .. line)
            end
        elseif Role() == "client" and encounterState.pending ~= nil and encounterState.pending.room == room then
            local ok = ApplyEncounterLine(encounter, encounterState.pending.line)
            NetLog("encounter: took host waves for " .. tostring(room) .. " - " .. tostring(ok))
            encounterState.pending = nil
        end

        return encounterState.real(currentRun, currentRoom, encounter, ...)
    end

    NetLog("encounter: wave relay installed")
end

local function OnEncounterMessage(text)
    local room, line = string.match(text, "^E (%S+) (.+)$")
    if room == nil then
        return false
    end

    if Role() ~= "client" then
        return true
    end

    encounterState.pending = { room = room, line = line }

    -- Бой мог уже начаться - тогда подменяем состав прямо сейчас.
    if CurrentRun ~= nil and CurrentRun.CurrentRoom ~= nil
        and CurrentRoomName() == room
        and CurrentRun.CurrentRoom.Encounter ~= nil then
        if ApplyEncounterLine(CurrentRun.CurrentRoom.Encounter, line) then
            NetLog("encounter: waves replaced in flight for " .. room)
            encounterState.pending = nil
        end
    end

    return true
end

-- Хост рассказывает про своих врагов десять раз в секунду.
--
-- Чужой опыт говорит ровно эту цифру: sekiro-coop гоняет игроков 60 Гц, а
-- врагов 5 Гц, и отсекает дельта-фильтром почти всё на простое. Десять - с
-- запасом, но в одном пакете, а не по врагу на пакет.
local ENEMIES_PER_PACKET = 10

-- Выключатель потока врагов - он же единственный способ ДОКАЗАТЬ, что вторая
-- копия врагов не водит сама.
--
-- Пока хозяин шлёт состояния, обе картинки сходятся в любом случае: и когда
-- зеркало показывает хозяйского врага, и когда у второй копии свой ИИ, просто
-- задавленный нашими же подтяжками. Различает их только тишина: хозяин молчит,
-- и если у второй враг продолжает идти - ИИ жив.
--
-- Чужая грабля того же класса: OOT True Co-op при сбое синхронизации молча
-- переключает врагов на локальный ИИ, счётчики растут, и система выглядит
-- работающей. Разбор - findings/как-доказать-молчание-ии.md.
--
-- Заодно это штатный откат: при сбое вторую копию можно вернуть на своих
-- врагов без перезапуска.
--
-- Флаг лежит в `enemyKeyStats` - таблице, объявленной ВЫШЕ по файлу. Первый
-- вариант клал его в `lastAt`, а она объявляется ниже `StreamEnemies`, и в теле
-- функции имя читалось как глобальное:
--     pump: step StreamEnemies failed: init.lua:1664:
--     attempt to index global 'lastAt' (a nil value)
-- Поток врагов при этом молча встал, и составы двух копий разъехались
-- (`Swarmer@3505,5240` у хозяина против `Swarmer@1513,5542` у второй). Новых
-- верхнеуровневых `local` заводить нельзя - их предел 200
-- (findings/предел-локальных-в-init.md).
function CoopNetEnemySync(state)
    enemyKeyStats.streamOff = not state
    NetLog("enemies: host stream " .. (state and "ON" or "OFF") .. " by request")
end

local function StreamEnemies()
    if Role() ~= "host" or CurrentRun == nil or ActiveEnemies == nil then
        return
    end

    if enemyKeyStats.streamOff then
        return
    end

    local room = CurrentRoomName()
    if room == nil then
        return
    end

    local parts = {}

    for id, enemy in pairs(ActiveEnemies) do
        local key = enemyKey[id]

        -- Мёртвых не трогаем вовсе.
        --
        -- Хост упал один раз - `Violation when reading address 0x5f`,
        -- 01.09.2026 12:57:41, разбор в findings/падение-хоста.md. Упала именно
        -- та копия, которая рассылает врагов: между обходом таблицы и нативным
        -- вызовом объект успевает исчезнуть (разбитая ваза, добитый враг), а
        -- запись из ActiveEnemies убирает Kill (Combat.lua:3310) не в тот же
        -- кадр.
        if key ~= nil and enemy.Health ~= nil and enemy.Health > 0 and not enemy.IsDead and IsPlaced(id) then
            -- Чтение под защитой: объект мог исчезнуть между проверкой и
            -- вызовом, и тогда нативная функция читает мусор. Одна такая
            -- секунда стоила падения хоста.
            --
            -- Имя клипа едет вместе с позицией: без него зеркальный враг -
            -- кукла. Локальный ИИ у него погашен (иначе он дерётся сам с
            -- собой), поэтому замах, выстрел и реакция на урон сами не
            -- проиграются. Что именно играть, скажет движок: GetAnimationName
            -- отдаёт точный клип.
            local ok, line = pcall(function()
                local at = GetLocation({ Id = id })
                if at == nil or type(at.X) ~= "number" then
                    return nil
                end

                local revision,health=enemyKeyStats.HostHealthState(enemy,key)
                if revision==nil then return nil end
                return string.format("%s,%d,%d,%d,%d,%d,%s", key, math.floor(at.X), math.floor(at.Y),
                    math.floor(GetAngle({ Id = id }) or 0), health,revision,
                    GetAnimationName({ Id = id }) or "-")
            end)

            if ok and line ~= nil then
                parts[#parts + 1] = line
            end
        end

        if #parts >= ENEMIES_PER_PACKET then
            NetSend("N2 " .. room .. " " .. table.concat(parts, ";"))
            parts = {}
        end
    end

    if #parts > 0 then
        NetSend("N2 " .. room .. " " .. table.concat(parts, ";"))
    end
end

-- Поток H, которым хост рассказывал про обоих героев, снят.
--
-- Он нёс ту же позицию хоста, что и P, и на клиенте тело партнёра правилось
-- дважды за такт вместо одного - удвоенная частота микро-шагов и есть то самое
-- ,,периодически смещается, хотя бежит ровно''. Теперь про своего героя
-- рассказывает только он сам, одним потоком P.

-- The joining side renders the pair but simulates neither, so its own keys must
-- not push the local bodies around.
local inputBlocked = false

local function BlockLocalInput()
    if inputBlocked or Role() ~= "client" then
        return
    end

    inputBlocked = true
    AddInputBlock({ Name = "CoopNetMirror" })
    NetLog("input: local control blocked, bodies follow the host")
end

-- Who plays which hero, and with which pad.
--
-- This is the change of approach. Streaming positions and ordering a mirrored
-- body to walk to them was worked at for days and could only ever slide, jump
-- or trail: the engine drives a hero from input, and a body pushed from outside
-- is not a hero being played, it is a puppet being dragged.
--
-- So input is what crosses the wire. Each copy carries two controllers that do
-- not physically exist: pad 1 is this machine's own hands, pad 0 is whatever
-- arrives from the partner. Both heroes are then simulated by the engine on
-- both machines from the same input - which is where animation, turning,
-- dashing and swinging come from for free, because the game is doing them
-- rather than us.
local REMOTE_PAD = 0
local LOCAL_PAD = 1

local padsBound = nil

local function KeepPads()
    if CurrentRun == nil or CoopSetPlayerGamepad == nil then
        return
    end

    local role = Role()
    if role ~= "host" and role ~= "client" then
        return
    end

    -- Whoever sits at this machine is player ONE on it, on both copies alike.
    --
    -- This is not a preference, it is forced by how the game is built. Read in
    -- the engine's own scripts: control events carry only the name of the
    -- control ("Attack1", "Rush"), never a device or a player, and every
    -- handler acts on CurrentRun.Hero - keyboard and pad are two taps into one
    -- stream. The local co-op mod then routes by player index from its native
    -- layer, and its default schema wires the keyboard to slot one
    -- (CoopControl.lua:14-27, and UseMouse is only ever touched for playerId 1).
    --
    -- So on the joining copy, where the partner used to be player one, the
    -- person's own keys drove the PARTNER's hero while their pad drove their
    -- own - one press, two heroes running. That is the bug the customer kept
    -- reporting, and it is mine: it appeared the moment local input stopped
    -- being blocked there.
    --
    -- Making the local person player one everywhere puts the keyboard and the
    -- pad on the same hero, which is the only arrangement the engine allows.
    local mine = 1
    local theirs = 2

    -- Оба слота привязаны, и первый тоже.
    --
    -- Была попытка не трогать игрока 1 вовсе - клавиатура и так его, зачем
    -- что-то навязывать. Оказалось, нельзя: без привязки движок не берёт с
    -- нашего пада ничего. Проверено числами - пад держал стик 30000,0 шесть
    -- секунд подряд (`local=30000,0` в логе состояния), герой был не заморожен,
    -- скорость 540, а с места не сдвинулся. Клавиатуре привязка не мешает:
    -- заказчик играл ею как раз при такой раскладке.
    --
    -- Re-applied on the pump's clock: the co-op mod resets every player's
    -- control schema whenever it leaves menu mode, which would quietly undo
    -- this and leave a hero unplayed.
    CoopSetPlayerGamepad(mine, LOCAL_PAD)
    CoopSetPlayerGamepad(theirs, REMOTE_PAD)

    -- Проверяем, что привязка ЛЕГЛА, а не что мы её попросили. Если оба героя
    -- окажутся на одном паду, одно нажатие поведёт двоих - и в логе это будет
    -- видно сразу, а не через час догадок.
    local got1 = CoopGetPlayerGamepad and CoopGetPlayerGamepad(1)
    local got2 = CoopGetPlayerGamepad and CoopGetPlayerGamepad(2)
    local stamp = tostring(mine) .. ":" .. tostring(got1) .. "/" .. tostring(got2)

    if padsBound ~= stamp then
        padsBound = stamp
        NetLog("pads: player " .. tostring(mine) .. " local, player " .. tostring(theirs) ..
            " network; engine says p1=" .. tostring(got1) .. " p2=" .. tostring(got2))
    end

    if got1 ~= nil and got1 == got2 then
        NetLog("pads: BOTH HEROES ON ONE PAD (" .. tostring(got1) .. ") - one press would move two")
    end
end

-- Keeping the camera on whoever is sitting at this screen.
--
-- Locking it once, when the first packet arrives, is not enough. Measured: the
-- far corner of the client's window did not change by a single pixel while its
-- own body ran across the room - the view sat where the other player stood, and
-- the same on the host. The game re-attaches its own camera as rooms and
-- presentations go by (room data even carries a BlockCameraReattach flag for
-- it), so one lock is simply overwritten later.
--
-- The local co-op mod hit this too and answered the same way: re-lock, over and
-- over. It did it every draw; here it rides the pump's clock, which is cheaper
-- and enough.
--
-- Which body is "mine" differs by side: the host plays player one, the joining
-- copy plays player two. Each screen follows its own player - unlike the local
-- co-op mod, which had to squeeze both into one view.
-- Три камерных значения в одной таблице: предел Lua - 200 локальных на файл.
local cameraState = { loggedFor = nil, lockedTo = nil, lockedAt = nil }

-- Что делают оба героя на ЭТОЙ копии.
--
-- Заказчик прислал кадр, где машут оба сразу, а в тот момент клавиатуру держала
-- одна копия. Значит вопрос не в том, кто взял нажатие, а в том, скольким
-- героям оно досталось - и это видно только по смене анимации у обоих, с
-- отметкой времени. Пишется лишь на изменение, поэтому лог не пухнет.
local lastActs = {}

local function WatchActs()
    if CurrentRun == nil then
        return
    end

    local first = MyHero()
    local second = rawget(CurrentRun, "Hero2")
    if first == nil or first.ObjectId == nil or second == nil or second.ObjectId == nil then
        return
    end

    local a = GetAnimationName({ Id = first.ObjectId }) or "-"
    local b = GetAnimationName({ Id = second.ObjectId }) or "-"

    if lastActs.a == a and lastActs.b == b then
        return
    end

    lastActs.a = a
    lastActs.b = b
    NetLog("acts: p1 " .. tostring(a) .. " | p2 " .. tostring(b))
end

-- Камеру у нас забирает сама игра, и это надо не догонять, а перехватывать.
--
-- В скриптах Hades 92 вызова LockCamera/PanCamera, и почти все нацелены на
-- CurrentRun.Hero: конец презентации комнаты, реакция на добивание, диалог,
-- подбор награды. А CurrentRun.Hero в кооп-моде виртуализирован - он отдаёт
-- героя ТЕКУЩЕЙ корутины, поэтому презентация, запущенная от чужого героя,
-- честно уводит камеру на него. На своём экране это выглядит как рывок в
-- сторону напарника и возврат - и чем он дальше, тем рывок заметнее, ровно как
-- описано.
--
-- Догонять это страховкой раз в пять секунд бессмысленно: увод длится ровно до
-- нашей следующей проверки. Поэтому оба вызова перехватываются: если камеру
-- ведут на тело напарника, цель подменяется на своё. Все прочие цели - боссы,
-- сундуки, точки презентаций - проходят как были.
-- И камерные - тоже одной таблицей, по той же причине.
local cameraHooks = { lock = nil, pan = nil, stolen = 0 }

local function OwnBody()
    if CurrentRun == nil then
        return nil
    end

    local mine = MyHero()
    return mine ~= nil and mine.ObjectId or nil
end

local function PartnerBody()
    if CurrentRun == nil then
        return nil
    end

    local partner = rawget(CurrentRun, "Hero2")
    return partner ~= nil and partner.ObjectId or nil
end

local function KeepOwnTarget(args)
    local mine = OwnBody()
    local theirs = PartnerBody()

    if args == nil or mine == nil or theirs == nil or mine == theirs then
        return args
    end

    local stolen = false

    if args.Id == theirs then
        args.Id = mine
        stolen = true
    end

    if type(args.Ids) == "table" then
        for i, id in ipairs(args.Ids) do
            if id == theirs then
                args.Ids[i] = mine
                stolen = true
            end
        end
    end

    if stolen then
        cameraHooks.stolen = cameraHooks.stolen + 1
        if cameraHooks.stolen <= 3 or cameraHooks.stolen % 20 == 0 then
            NetLog("camera: the game aimed at the partner, kept on own body (" .. tostring(cameraHooks.stolen) .. ")")
        end
    end

    return args
end

local function InstallCameraGuard()
    if cameraHooks.lock ~= nil or LockCamera == nil or PanCamera == nil then
        return
    end

    cameraHooks.lock = LockCamera
    cameraHooks.pan = PanCamera

    LockCamera = function(args)
        return cameraHooks.lock(KeepOwnTarget(args))
    end

    PanCamera = function(args)
        return cameraHooks.pan(KeepOwnTarget(args))
    end

    NetLog("camera: guard installed")
end

-- ЛЕНТА КАМЕРЫ: каждый вызов камеры игры - кто позвал и на что нацелил.
--
-- Заказчик: «почему второй игрок постоянно без камеры?» На экране второй копии
-- её героя нет, а ручной `LockCamera` на её тело вид не сдвинул. Гадать дальше
-- нельзя - две версии уже не подтвердились, поэтому пишется наблюдение. Класс
-- взят из карты (`findings/камера-второго.md`): 35 мест `LockCamera`, 50
-- `PanCamera`, 35 `FocusCamera`, зажимы, привязка мыши и обзорные сцены.
-- Оборачиваем поверх нашей же защиты камеры, поэтому в ленту попадает то, что
-- просила сама игра, до подмены цели.
cameraHooks.traceCount = 0
cameraHooks.traceNames = {
    "LockCamera", "PanCamera", "UnlockCamera", "FocusCamera",
    "SetCameraClamp", "ClearCameraClamp", "SetCameraFocusOverride",
    "ClearCameraFocusOverride", "ZeroMouseTether", "UnzeroMouseTether", "AdjustZoom",
    -- Полноэкранные эффекты - в ту же ленту. Падение 38 у второй
    -- (`hashtable<HashGuid,float>::DoFreeNodes`) стоит в кадре рисования:
    -- `App::Draw → DrawFullscreenQuad → RenderParams::operator=`, память
    -- таблицы уже занята чужим массивом (`findings/падение-38-загрузка-карты.md`).
    -- Две версии не подтвердились - пишем, какие эффекты шли перед сменой карты.
    "AdjustColorGrading", "AdjustFullscreenBloom", "AdjustRadialBlurStrength",
    "AdjustRadialBlurDistance",
}

cameraHooks.Trace = function()
    if cameraHooks.traced or cameraHooks.lock == nil then
        return
    end

    cameraHooks.traced = true

    for _, name in ipairs(cameraHooks.traceNames) do
        local real = _G[name]

        if type(real) == "function" then
            _ENV[name] = function(args, ...)
                cameraHooks.traceCount = cameraHooks.traceCount + 1

                if cameraHooks.traceCount <= 20000 then
                    local who = "?"
                    if debug ~= nil and debug.getinfo ~= nil then
                        -- Уровень 3: 1 - pcall, 2 - эта обёртка, 3 - кто позвал.
                        local ok, info = pcall(debug.getinfo, 3, "Sln")
                        if ok and info ~= nil then
                            who = tostring(info.name) .. "@" .. tostring(info.short_src) .. ":" .. tostring(info.currentline)
                        end
                    end

                    local target = "-"
                    if type(args) == "table" then
                        if args.Id ~= nil then
                            target = tostring(args.Id)
                        elseif type(args.Ids) == "table" then
                            local ids = {}
                            for _, id in ipairs(args.Ids) do
                                ids[#ids + 1] = tostring(id)
                            end
                            target = table.concat(ids, "+")
                        elseif args.Fraction ~= nil then
                            target = "zoom" .. tostring(args.Fraction)
                        elseif args.Name ~= nil then
                            target = tostring(args.Name)
                        end
                    elseif args ~= nil then
                        target = tostring(args)
                    end

                    local mine = MyHero()
                    NetLog(string.format("cam: %s target=%s dur=%s from %s | hero=%s mine=%s",
                        name, target, tostring(type(args) == "table" and args.Duration or nil), who,
                        tostring(CurrentRun ~= nil and CurrentRun.Hero ~= nil and CurrentRun.Hero.ObjectId or nil),
                        tostring(mine ~= nil and mine.ObjectId or nil)))
                end

                return real(args, ...)
            end
        end
    end

    NetLog("camera: trace installed")
end

-- Строка состояния тел раз в две секунды: какое тело своё, какое напарника, где
-- они и живы ли. Вместе с лентой различает «камера не туда» и «рисуется не то
-- тело».
cameraHooks.State = function()
    if CurrentRun == nil or CurrentRun.Hero == nil then
        return
    end

    local now = _worldTime or 0
    if now - (cameraHooks.stateAt or 0) < 2.0 then
        return
    end
    cameraHooks.stateAt = now

    local function where(id)
        if id == nil then
            return "-"
        end
        local at = GetLocation({ Id = id })
        if at == nil or type(at.X) ~= "number" then
            return tostring(id) .. "@unplaced"
        end
        return string.format("%s@%d,%d", tostring(id), math.floor(at.X), math.floor(at.Y))
    end

    local mine = MyHero()
    local partner = rawget(CurrentRun, "Hero2")
    local players = GetIdsByType({ Name = "_PlayerUnit" }) or {}
    local list = {}
    for _, id in pairs(players) do
        list[#list + 1] = tostring(id)
    end

    NetLog(string.format("CAMSTATE room=%s hero=%s dead=%s mine=%s partner=%s players=%s",
        tostring(CurrentRun.CurrentRoom ~= nil and CurrentRun.CurrentRoom.Name or nil),
        where(CurrentRun.Hero.ObjectId), tostring(CurrentRun.Hero.IsDead),
        where(mine ~= nil and mine.ObjectId or nil),
        where(partner ~= nil and partner.ObjectId or nil),
        table.concat(list, ",")))
end

local function KeepCamera()
    if CurrentRun == nil then
        return
    end

    InstallCameraGuard()

    -- Player one is this machine's own person on both copies now, so the camera
    -- question has one answer everywhere.
    local mine = MyHero()

    if mine == nil or mine.ObjectId == nil or not IsPlaced(mine.ObjectId) then
        return
    end

    if cameraState.loggedFor ~= mine.ObjectId then
        cameraState.loggedFor = mine.ObjectId
        NetLog("camera: following own body " .. tostring(mine.ObjectId))
    end

    -- Раз на тело, а не десять раз в секунду.
    --
    -- Пара UnlockCamera + LockCamera, повторяемая на каждом тике, дёргала камеру
    -- заново по десять раз в секунду - заказчик увидел это как тряску экрана.
    -- Привязка нужна только тогда, когда тело сменилось (новая комната, новое
    -- тело) или когда игра её перебила; и то и другое ловится по смене id и
    -- редкой проверкой, а не постоянным передёргиванием.
    -- Игра всё-таки перехватывает камеру на презентациях, поэтому редкая
    -- страховка остаётся: раз в пять секунд, а не десять раз в секунду.
    local now = _worldTime or 0

    if cameraState.lockedTo ~= mine.ObjectId then
        -- Тело сменилось - новая комната, новое тело. Тут отпустить старую
        -- привязку надо, иначе камера останется на исчезнувшем объекте.
        cameraState.lockedTo = mine.ObjectId
        cameraState.lockedAt = now
        UnlockCamera()
        cameraHooks.lock({ Ids = { mine.ObjectId }, Duration = 0.0 })
        NetLog("cam: mod lock on own body " .. tostring(mine.ObjectId))
        return
    end

    -- Периодической страховки больше нет.
    --
    -- Она ставила захват с Duration = 0.0 раз в пять секунд, то есть жёстко
    -- возвращала камеру в точку под героем. Камера в Hades ведёт героя с
    -- упреждением и отстаёт на доли секунды, так что каждый такой захват - это
    -- скачок вида и есть, ровно с той периодичностью, о которой говорил
    -- заказчик. Держать камеру теперь незачем: чужие вызовы перехватываются
    -- выше по коду, а привязка обновляется при смене тела.
end

-- Several position packets can be waiting when a frame comes round, and only
-- the newest one says anything useful - the older ones are places the hero has
-- already left. Worse, applying them all in one frame made every one after the
-- first look like it arrived in zero time, so the host's speed read as zero and
-- the body crawled: the gap went from a steady 10 px to a ragged 32-48 px.
-- Ошибка не прыжком, а по чуть-чуть.
--
-- Раньше здесь стоял порог в 60 px и рывок на всю разницу раз в секунду. На
-- бегу отставание как раз такое и есть - полсотни пикселей это одна десятая
-- секунды сети при скорости 540 px/s - поэтому рывок случался почти каждую
-- секунду. Заказчик увидел ровно это: "периодически игрок смещается, хотя
-- бежит ровно".
--
-- Теперь на каждый пакет тело подвигается на малую долю ошибки: пара пикселей
-- за раз, тридцать раз в секунду. Такое смещение глазом не ловится, а ошибка
-- всё равно сходит на нет за доли секунды. Прыжок остался только на случай,
-- который иначе не закрыть: смена комнаты и рывок через полкарты.
-- Порог, ниже которого сеть тело НЕ трогает.
--
-- Двенадцати пикселей мало: тело напарника уже ведёт его собственный ввод, и
-- наша поправка ложится поверх честного шага. Замер бега по парным рядам (шаг за
-- 50 мс) показал это прямо:
--
--   хост, своё тело: 29 27 29 29 28 28 29 30 26 24 27 26   - разброс +-3
--   клиент, зеркало: 30 40 23 35 28 19 32 24 23 21 18 29   - разброс +-11
--
-- То есть ход у зеркала рваный именно из-за подтяжек: 40 и 18 идут подряд. Раз
-- тело и так играет от того же нажатия, сеть должна вмешиваться только когда
-- копии реально разъехались, а не подправлять каждый шаг.
-- Порог оставлен маленьким намеренно.
--
-- Шестьдесят пикселей мёртвой зоны заказчик увидел сразу: «игроки вообще
-- перестали синхронизироваться и скользят». Так и есть - при такой зоне копии
-- расходятся на полкорпуса и никто их не сводит. Ровность хода теперь даёт не
-- мёртвая зона, а буфер показа (SmoothBodies), поэтому порог здесь снова
-- маленький: он нужен только чтобы не гонять тело из-за шума в один пиксель.
local IGNORE = 8         -- px; ближе этого правит уже не сеть, а шум
local SOFT_SHARE = 0.15  -- какую долю ошибки забирать за пакет
local SOFT_MAX = 6       -- px; потолок одного шага, чтобы не мелькало
local HARD_JUMP = 600    -- px; дальше этого мягко догонять бессмысленно
local jumpedAt = {}

local LEAD = 0.08        -- секунд упреждения: столько пакет живёт до применения

-- share и cap задают, насколько резко тянуть. У героя они мягкие: его ведёт свой
-- же ввод, и сеть только подправляет. У зеркального врага ввода нет вовсе -
-- его локальный ИИ погашен, - поэтому тянуть надо всерьёз, иначе он отстанет
-- навсегда: замерено 334 px отставания при мягких значениях.
-- Куда тянуть тело напарника и насколько мы уже дотянули.
--
-- Заказчик: «на экране первого игрока всё рваное». Врагов мы уже перевели на
-- покадровый показ, а тело напарника осталось на старом пути: коррекция
-- применялась В МОМЕНТ ПРИХОДА ПАКЕТА, шагом до шести пикселей. Тридцать таких
-- шагов в секунду - это и есть рябь: между пакетами тело идёт своим ходом, а на
-- пакете дёргается вбок. Кадров при этом втрое больше, чем пакетов.
--
-- Теперь пакет только СТАВИТ ЦЕЛЬ, а выбирается ошибка каждый кадр по чуть-чуть
-- (та самая «резиновая нить» из Gaffer On Games с плавным фактором вместо
-- скачка). Шаг за кадр получается меньше пикселя и глазом не ловится.
-- У чужого тела остаётся ОДИН источник движения - позиция с его машины.
--
-- Было два: его нажатия, приезжающие по сети (тело идёт само), и наши поправки
-- позиции поверх. Замер бега это и показал: шаг своего тела ровный, СКО 2.5 px,
-- а у зеркала 5.2 px с выбросами 52 и 38 при среднем 28 - два источника на одно
-- тело складываются и рвут ход.
--
-- Теперь тело напарника показывается ровно так же, как зеркальный враг: держим
-- два последних снимка и каждый кадр ставим тело туда, где напарник был
-- BODY_DELAY назад. Нажатия по-прежнему приходят и играют анимацию (бег, удар,
-- рывок) - но КУДА тело встанет, решает только позиция с его машины.
local bodyTrack = {}

local BODY_DELAY = 0.05   -- секунд; показываем прошлое между двумя снимками
local BODY_CATCH = 30     -- px; дальше этого догоняем свежую точку
local BODY_JUMP = 500     -- px; дальше этого переносим разом
local BODY_SHARE = 0.10   -- доля ошибки, выбираемая за кадр в обычном беге
-- Потолок подъезда за кадр. Восьми десятых пикселя хватило, чтобы убрать
-- скольжение (СКО шага зеркала 1.5 px против 1.4 у своего тела), но копии
-- расходились до 123 px - это два корпуса, видно глазом. Два пикселя за кадр -
-- это 7% от шага бега (28 px за 50 мс) и 120 px в секунду догона: подъезд ниже
-- порога заметности, а разъехаться надолго уже не дают.
local BODY_CREEP = 2.0

-- Путь владельца: история его точек, по которой тело показывается С ЗАДЕРЖКОЙ.
--
-- Живой замер 03.10 (кадр за кадром, walk-dbg на хосте): человек бежит рывками
-- по 0,3-0,5 с, а `Move` с места стартует 0,15-0,25 с (клип `Start`), поэтому
-- зеркало, гнавшееся за ТЕКУЩЕЙ точкой, всё время было в разгоне, отставало на
-- 40-60 px и на каждой остановке переносилось телепортом - «постоянные
-- телепортации, рывки». Теперь тело идёт по пути владельца, каким тот был
-- PATH_DELAY назад: скорость и направление известны заранее (они лежат в
-- буфере), приказ на старт отдаётся на 0,2 с раньше, чем путь тронется, и
-- разгон прячется в задержке.
Buddy.PATH_DELAY = 0.25
Buddy.hist = {}

function Buddy.PushPath(id, x, y, now)
    local h = Buddy.hist[id]
    if h == nil then
        h = {}
        Buddy.hist[id] = h
    end
    local last = h[#h]
    if last ~= nil and now <= last.t then
        return
    end
    h[#h + 1] = { t = now, x = x, y = y }
    while #h > 40 or (h[1] ~= nil and now - h[1].t > 2) do
        table.remove(h, 1)
    end
end

-- Где был владелец в момент T, с какой скоростью и в какую сторону шёл.
-- Когда владелец встал: время первой из последних точек, лежащих в 1,5 px от
-- самой свежей.
function Buddy.StopTime(id)
    local h = Buddy.hist[id]
    local n = h ~= nil and #h or 0
    if n == 0 then
        return nil
    end
    local last = h[n]
    local t = last.t
    for i = n - 1, 1, -1 do
        local dx, dy = h[i].x - last.x, h[i].y - last.y
        if dx * dx + dy * dy > 2.25 then
            break
        end
        t = h[i].t
    end
    return t
end

-- Последний заход: тело дошло до конечной точки (или проскочило её) - Stop.
-- Сам `Move` у метки тело не тормозит (стенд 03.10: пробег 74 px мимо метки).
function Buddy.SettleCheck(id, ord, at, now)
    if ord == nil or not ord.final or ord.stopped or ord.ex == nil or now <= (ord.at or 0) + 0.02 then
        return
    end
    local dx, dy = ord.ex - at.X, ord.ey - at.Y
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < 14 then
        ord.stopped = true
        pcall(Stop, { Id = id })
    end
end

-- Две метки на тело, приказы идут то к одной, то к другой.
function Buddy.NextMarker(id)
    Buddy.markers = Buddy.markers or {}
    local pair = Buddy.markers[id]
    if pair == nil then
        pair = {}
        Buddy.markers[id] = pair
    end
    pair.flip = not pair.flip
    local key = pair.flip and 1 or 2
    local m = pair[key]
    if m == nil then
        local ok, spawned = pcall(SpawnObstacle, {
            Name = "InvisibleTarget",
            Group = "Standing",
            DestinationId = id,
            OffsetX = 0,
            OffsetY = 0,
        })
        if not ok or spawned == nil then
            return nil
        end
        pair[key] = spawned
        m = spawned
    end
    return m
end

function Buddy.PathAt(id, T)
    local h = Buddy.hist[id]
    local n = h ~= nil and #h or 0
    if n == 0 then
        return nil
    end
    if n == 1 or T <= h[1].t or T >= h[n].t then
        local p = (T <= h[1].t) and h[1] or h[n]
        return p.x, p.y, 0, 0, 0, p
    end
    for i = n - 1, 1, -1 do
        if h[i].t <= T then
            local a, b = h[i], h[i + 1]
            local span = b.t - a.t
            local f = span > 0 and (T - a.t) / span or 0
            local dx, dy = b.x - a.x, b.y - a.y
            local d = math.sqrt(dx * dx + dy * dy)
            local ux, uy = 0, 0
            if d > 0.5 then
                ux, uy = dx / d, dy / d
            end
            if a and b and a.vx and a.vy and b.vx and b.vy
                and a.dash == b.dash and a.placement == b.placement
                and span > 0 and span <= 0.18
                and d > 0 and (d / span) >= 5 and (d / span) <= 1100
                and a.clip and b.clip
                and (a.clip:match("^ZagreusRun") or a.clip:match("^ZagreusWalk") or a.clip:match("^ZagreusStart"))
                and (b.clip:match("^ZagreusRun") or b.clip:match("^ZagreusWalk") or b.clip:match("^ZagreusStart")) then
                local dot0 = a.vx * dx + a.vy * dy
                local dot1 = b.vx * dx + b.vy * dy
                if dot0 >= 0 and dot1 >= 0 then
                    local s0 = (a.move == 0) and 0 or math.min(1.5, math.max(0, dot0 * span / (d * d)))
                    local s1 = (b.move == 0) and 0 or math.min(1.5, math.max(0, dot1 * span / (d * d)))
                    local f2 = f * f
                    local f3 = f2 * f
                    local h = (-2 * f3 + 3 * f2)
                        + s0 * (f3 - 2 * f2 + f)
                        + s1 * (f3 - f2)
                    local k = (-6 * f2 + 6 * f)
                        + s0 * (3 * f2 - 4 * f + 1)
                        + s1 * (3 * f2 - 2 * f)
                    return a.x + dx * h, a.y + dy * h,
                        math.min(1100, math.max(0, k * d / span)),
                        dx / d, dy / d, a
                end
            end
            return a.x + dx * f, a.y + dy * f, span > 0 and d / span or 0, ux, uy, a
        end
    end
    return h[1].x, h[1].y, 0, 0, 0, h[1]
end

local function AimBody(id, x, y, now)
    if id == nil or x == nil or y == nil then
        return
    end

    local track = bodyTrack[id]
    now = now or (_worldTime or 0)
    Buddy.PushPath(id, x, y, now)

    -- Скорость и направление владельца по потоку его точек: они нужны и
    -- ведению зеркала `Move`-ом, и решению, крутить ли ему угол. До 03.10
    -- `PartnerMotion` не звал никто, `PartnerSpeed` всегда отвечал нулём.
    PartnerMotion(id, x, y, now)

    if track == nil then
        bodyTrack[id] = { px = x, py = y, pt = now - 0.033, x = x, y = y, t = now }
        return
    end

    if now <= track.t then
        track.x = x
        track.y = y
        return
    end

    track.px = track.x
    track.py = track.y
    track.pt = track.t
    track.x = x
    track.y = y
    track.t = now
end

-- Метка, за которой идёт чужое тело.
--
-- Телепортом чужого героя вести нельзя: движок не считает такое тело идущим и
-- гасит походку. Замерено сразу после перехода на показ состоянием - клип
-- зеркала все тридцать кадров стоял в `Stop`, хотя хозяин бежал. У врагов этой
-- беды нет: им ИИ погашен, и поставленный клип держится. У героя своя логика
-- состояния, и она клип перебивает.
--
-- Поэтому тело ведём единственным способом, который в этом движке включает
-- локомоцию: `Move` к невидимой метке (это же записано в граблях проекта).
-- Метку ставим туда, где хозяин был BODY_DELAY назад, - и походку играет сам
-- движок, под фактическую скорость. Ногам скользить не от чего: они идут ровно
-- столько, сколько тело проходит.
local bodyMarker = {}
local bodyOrder = {}

local function BodyMarker(id)
    local marker = bodyMarker[id]
    if marker ~= nil then
        return marker
    end

    local ok, spawned = pcall(SpawnObstacle, {
        Name = "InvisibleTarget",
        Group = "Standing",
        DestinationId = id,
        OffsetX = 0,
        OffsetY = 0,
    })

    if not ok or spawned == nil then
        return nil
    end

    bodyMarker[id] = spawned
    return spawned
end

-- Любой перенос чужого тела телепортом - с причиной в журнале, если он заметен
-- глазом (от 20 px). Чтобы рывки ловить по логу живой игры, не прося никого
-- бегать под запись: `jump: <причина> <px> ...`.
function Buddy.BodyTeleport(id, dx, dy, why, gap, v)
    local size = math.sqrt(dx * dx + dy * dy)
    if size >= 20 then
        Buddy.jumpCount = (Buddy.jumpCount or 0) + 1
        if Buddy.jumpCount <= 400 or Buddy.jumpCount % 50 == 0 then
            NetLog(string.format("jump: %s %.0f px gap %.0f path-v %.0f order %s (%d)", why, size, gap or -1, v or -1,
                tostring(Buddy.bodyOrder ~= nil and Buddy.bodyOrder.moving), Buddy.jumpCount))
        end
    end
    pcall(Teleport, { Id = id, DestinationId = id, OffsetX = dx, OffsetY = dy })
end


-- Drive the replica through the same physics input as the real player.
-- The remote owner supplies a timed path; normal corrections are velocity,
-- never Teleport or a pathfinding destination. Native locomotion owns clips.
Buddy.NATIVE_DELAY = 0.095 -- buffer the 50 ms HC poll plus WAN jitter

function Buddy.OwnerSampleTime(sent, room, now)
    if sent == nil then return now end
    local clock = Buddy.ownerClock
    local offset = now - sent
    if clock == nil or clock.room ~= room or sent < (clock.last or sent) or now < (clock.now or now) then
        clock = { room = room, offset = offset, samples = {} }
        Buddy.ownerClock = clock
    end
    -- Simulation clocks can diverge during a local presentation or pause.
    -- A rolling median rejects arrival jitter without keeping an obsolete
    -- clock offset forever. Retiming all buffered samples preserves their
    -- original intervals and cannot move the body by itself.
    clock.samples = clock.samples or {}
    table.insert(clock.samples, offset)
    if #clock.samples > 9 then table.remove(clock.samples, 1) end
    local offsets = {}
    for i, value in ipairs(clock.samples) do offsets[i] = value end
    table.sort(offsets)
    local fresh = offsets[math.ceil(#offsets / 2)]
    if math.abs(offset - fresh) > 0.25 then
        fresh = offset
        clock.samples = { offset }
    end
    local delta = fresh - clock.offset
    if delta ~= 0 then
        for _, point in ipairs(Buddy.hist[Buddy.Id] or {}) do point.t = point.t + delta end
        local track = bodyTrack[Buddy.Id]
        if track ~= nil then track.t, track.pt = track.t + delta, track.pt + delta end
        clock.offset = fresh
    end
    clock.last, clock.now = sent, now
    return sent + clock.offset
end

-- Only the animations assigned to the game's dash weapons belong to native
-- displacement. Attack names can contain Dash too (Talos' magnetic cutter).
function Buddy.IsNativeDashClip(name)
    if type(name)~="string" then return false end
    local clips=Buddy.nativeDashAnimations
    if clips==nil then
        if WeaponSets==nil or TraitData==nil or GetBaseDataValue==nil then return false end
        clips={}
        local weapons={}
        local properties={FireGraphic=true}
        local function add(value)
            if type(value)=="string" and value~="" and value~="null" then clips[value]=true end
        end
        for _,weapon in pairs(WeaponSets.HeroRushWeapons or {}) do
            weapons[weapon]=true
            for property in pairs(properties) do
                local ok,value=pcall(GetBaseDataValue,{Type="Weapon",Name=weapon,Property=property})
                if ok then add(value) end
            end
        end
        for _,trait in pairs(TraitData) do
            for _,change in pairs(trait.PropertyChanges or {}) do
                if properties[change.WeaponProperty] then
                    local targets=weapons[change.WeaponName]
                    for _,weapon in pairs(change.WeaponNames or {}) do targets=targets or weapons[weapon] end
                    if targets then add(change.ChangeValue) end
                end
            end
        end
        Buddy.nativeDashAnimations=clips
    end
    return clips[name]==true
end

function Buddy.OnReplayDashFired(id,weapon)
    local track=bodyTrack[id]
    local pending=track and track.pendingDashAttack
    if pending and pending.weapon==weapon then
        pending.at=_worldTime or 0
        track.firedDashAttack=pending
        track.pendingDashAttack=nil
    end
end

function Buddy.DashAttackReady(id,event)
    local now=_worldTime or 0
    local track=bodyTrack[id]
    local fired=track and track.firedDashAttack
    local expected=event.dashAttack
    if fired and fired.room==CurrentRun.CurrentRoom and fired.peer==Buddy.PeerFeatures().key then
        if fired.serial>expected.serial then return true end
        if fired.serial==expected.serial then return now-fired.at>=expected.milliseconds/1000 end
    end
    -- Motion snapshots are replaceable. If the matching dash never arrives,
    -- fall back to the normal weapon replay instead of blocking the queue.
    return now-event.at>=0.28
end

function Buddy.NativeDash(id, track, sample, speed, ux, uy)
    if sample == nil then return end
    local dashing = Buddy.IsNativeDashClip(sample.clip)
    local fresh
    if sample.dash ~= nil then
        fresh = sample.dash > 0 and sample.dash > (track.nativeDash or 0)
    else
        fresh = dashing and not track.nativeDashing
    end
    if not fresh then track.nativeDashing=dashing return end
    if (_worldTime or 0)<(track.dashRetryAt or -1) then return end
    if not Buddy.ActionReady(sample) then return end
    local weapon = sample.weapon or "RushWeapon"
    if WeaponSets == nil or not Contains(WeaponSets.HeroRushWeapons or {}, weapon) then return end
    local at = GetLocation({ Id = id })
    if at == nil then return end
    if speed < 10 then
        local angle = math.rad(sample.angle or track.nativeAngle or 0)
        ux, uy = math.cos(angle), -math.sin(angle)
    end
    local dx, dy = ux * 400, uy * 400
    local original
    if sample.ddx ~= nil and sample.ddy ~= nil and (sample.ddx~=0 or sample.ddy~=0) then
        dx, dy = sample.ddx, sample.ddy
        track.nativeDashRanges = track.nativeDashRanges or {}
        original = track.nativeDashRanges[weapon]
        Buddy.NoAimLine(id, weapon)
        if original == nil then
            original = { range = GetWeaponDataValue({ Id = id, WeaponName = weapon, Property = "WeaponRange" }),
                max = GetWeaponDataValue({ Id = id, WeaponName = weapon, Property = "BlinkMaxRange" }) }
            track.nativeDashRanges[weapon] = original
        end
        local distance = math.sqrt(dx * dx + dy * dy)
        for _, property in ipairs({ "WeaponRange", "BlinkMaxRange" }) do
            SetWeaponProperty({ WeaponName = weapon, DestinationId = id, Property = property,
                Value = distance, ValueChangeType = "Absolute" })
        end
    end
    track.nativeDashLease = sample.dash
    local target = SpawnObstacle({ Name = "InvisibleTarget", Group = "Scripting",
        LocationX = at.X + dx, LocationY = at.Y + dy })
    SetGoalAngle({ Id = id, Angle = math.deg(math.atan2(-dy, dx)) % 360, CompleteAngle = true })
    Buddy.NoAimLine(id, weapon)
    if sample.dash and Buddy.HasPeerFeature("SC3") then
        track.pendingDashAttack={weapon=weapon,serial=sample.dash,room=CurrentRun.CurrentRoom,
            peer=Buddy.PeerFeatures().key}
    end
    local ok, err = Buddy.FireFromMirror({ Weapon = weapon, Id = id,
        DestinationId = target, AutoEquip = true })
    if ok then
        track.nativeDash=sample.dash
        track.nativeDashing=dashing
        track.dashRetryAt=nil
    else
        track.pendingDashAttack=nil
        track.dashRetryAt=(_worldTime or 0)+0.05
    end
    thread(function()
        wait(0.35)
        pcall(Destroy, { Id = target })
        if original ~= nil and bodyTrack[id] == track and track.nativeDashLease == sample.dash then
            for property, value in pairs({ WeaponRange = original.range, BlinkMaxRange = original.max }) do
                if type(value) == "number" then
                    pcall(SetWeaponProperty, { WeaponName = weapon, DestinationId = id, Property = property,
                        Value = value, ValueChangeType = "Absolute" })
                end
            end
        end
    end)
    Buddy.nativeDashCount = (Buddy.nativeDashCount or 0) + 1
    if not ok or Buddy.nativeDashCount <= 5 or Buddy.nativeDashCount % 100 == 0 then
        NetLog("motion: native dash " .. tostring(sample.dash) .. " " .. weapon ..
            " ok=" .. tostring(ok) .. (ok and "" or (" " .. tostring(err))))
    end
end

-- Keep continuous native input between LAN snapshots. Once the render time
-- passes the latest point, predict at most one snapshot interval; after a
-- missing packet the prediction stops rather than running indefinitely.
function Buddy.MotionLead(a,b,age)
  if not a then return b.x,b.y,0,0,0,b end
  local dt = b.t - a.t
  if not (dt > 0 and dt <= 0.18) then return b.x,b.y,0,0,0,b end
  if type(b.clip) ~= "string" or not (b.clip:match("^ZagreusRun") or b.clip:match("^ZagreusWalk") or b.clip:match("^ZagreusStart")) then return b.x,b.y,0,0,0,b end
  if b.move == 0 then return b.x,b.y,0,0,0,b end
  if b.dash ~= a.dash or b.placement ~= a.placement then return b.x,b.y,0,0,0,b end
  local vx,vy = b.vx,b.vy
  local speed = math.sqrt(vx*vx + vy*vy)
  if speed < 5 or speed > 1101 then return b.x,b.y,0,0,0,b end
  local dx,dy = b.x - a.x, b.y - a.y
  local mdx,mdy = dx/dt, dy/dt
  local mspeed = math.sqrt(mdx*mdx + mdy*mdy)
  if mspeed < 5 or mspeed > 1101 then return b.x,b.y,0,0,0,b end
  local ux,uy = vx/speed, vy/speed
  local dot = (ux*mdx + uy*mdy)/mspeed
  if dot <= 0 or math.acos(dot > 1 and 1 or dot) > math.rad(45) then return b.x,b.y,0,0,0,b end
  if a.vx ~= nil and a.vy ~= nil then
    local aox,aoy = a.vx,a.vy
    local aspeed = math.sqrt(aox*aox + aoy*aoy)
    if aspeed > 0 then
      local adot = (aox/aspeed)*ux + (aoy/aspeed)*uy
      if adot < 0.5 then return b.x,b.y,0,0,0,b end
    end
  end
  local horizon = math.min(0.15, 96/speed)
  local elapsed = math.min(age, horizon)
  local lead = elapsed * (1 - 0.5*elapsed/horizon)
  return b.x + vx*lead, b.y + vy*lead, speed*(1 - elapsed/horizon), ux, uy, b
end

function Buddy.NativePath(id, shown)
    local h = Buddy.hist[id]
    local n = h ~= nil and #h or 0
    if n>=1 and h[n].vx~=nil and shown>=h[n].t then return Buddy.MotionLead(h[n-1],h[n],shown-h[n].t) end
    if n < 2 or shown < h[n].t then return Buddy.PathAt(id, shown) end
    local a, b = h[n - 1], h[n]
    local span = b.t - a.t
    if span <= 0 or span > 0.18 or a.dash ~= b.dash or b.move == 0
        or (b.clip and not IsLocomotion(b.clip)) then return b.x, b.y, 0, 0, 0, b end
    local dx, dy = b.x - a.x, b.y - a.y
    local distance = math.sqrt(dx * dx + dy * dy)
    local speed = distance / span
    -- Dash displacement is an event replayed by NativeDash, not walking input.
    if distance < 0.5 or speed > 1100 then return b.x, b.y, 0, 0, 0, b end
    local age = math.max(0, shown - b.t)
    local horizon = math.min(0.10, 96 / speed)
    local elapsed = math.min(age, horizon)
    local lead = elapsed * (1 - 0.5 * elapsed / horizon)
    local ux, uy = dx / distance, dy / distance
    return b.x + speed * ux * lead, b.y + speed * uy * lead,
        speed * (1 - elapsed / horizon), ux, uy, b
end

function Buddy.NativeStep(id, track, now)
    local at = GetLocation({ Id = id })
    if at == nil or type(at.X) ~= "number" then return end
    if track.nativeAt == nil or now < track.nativeAt then
        Stop({ Id = id })
        Buddy.pendingMove = nil
        Buddy.bodyOrder = nil
        -- Initial placement of a newly created replica, not walking.
        Buddy.BodyTeleport(id, track.x - at.X, track.y - at.Y, "native-spawn-align")
        track.nativeAt = now
        track.nativePlacement = track.ownerPlacement or 0
        local h = Buddy.hist[id]
        track.nativeDash = h ~= nil and h[1] ~= nil and h[1].dash or 0
        track.nativeAngle = GetAngle({ Id = id }) or 0
        return
    end
    if track.nativePlacement ~= (track.ownerPlacement or 0) then
        -- StepAside is a one-time owner teleport, not a walking trajectory.
        Stop({ Id = id })
        Buddy.BodyTeleport(id, track.x - at.X, track.y - at.Y, "owner-entry-placement")
        track.nativePlacement = track.ownerPlacement or 0
        local h = Buddy.hist[id]
        if h ~= nil and #h > 0 then Buddy.hist[id] = { h[#h] } end
        track.nativeAt = now
        return
    end
    local dt = now - track.nativeAt
    track.nativeAt = now
    if dt <= 0 or dt > 0.1 then return end
    local x, y, speed, ux, uy, sample = Buddy.NativePath(id, now - Buddy.NATIVE_DELAY)
    if x == nil then return end
    Buddy.NativeDash(id, track, sample, speed, ux, uy)
    -- A weapon's native impulse is not walking input. Replaying that velocity
    -- as a stick command cancels the owner's attack/recovery animation.
    -- Retain native motion while the owner has no movement input; walking
    -- during an attack remains enabled when its actual strength is nonzero.
    if sample and sample.move == 0 and sample.clip and
        (string.find(sample.clip, "Attack", 1, true) or string.find(sample.clip, "Fire", 1, true)
        or string.find(sample.clip, "Parry", 1, true) or string.find(sample.clip, "Charge", 1, true)) then
        return
    end
    local dx, dy = x - at.X, y - at.Y
    local error = math.sqrt(dx * dx + dy * dy)
    local cx, cy = dx * 6, dy * 6
    local correction = math.sqrt(cx * cx + cy * cy)
    if correction > 270 then cx, cy = cx * 270 / correction, cy * 270 / correction end
    if speed < 5 and error < 6.0 then cx, cy = 0, 0 end
    local vx, vy = speed * ux + cx, speed * uy + cy
    local wantedSpeed = math.sqrt(vx * vx + vy * vy)
    local angle = track.nativeAngle or 0
    if wantedSpeed > 0.1 then
        angle = math.deg(math.atan2(-vy, vx)) % 360
        track.nativeAngle = angle
    end
    local base = tonumber(GetUnitDataValue({ Id = id, Property = "Speed" })) or 540
    if base < 1 then base = 540 end
    local strength = math.min(2, wantedSpeed / base)
    local keepFacing = speed < 5 or (sample ~= nil and sample.clip ~= nil and not IsLocomotion(sample.clip))
    local ok = NetUnitInput(id, angle, strength, dt, keepFacing)
    if not ok and not track.nativeFailed then
        track.nativeFailed = true
        NetLog("motion: replica input unavailable; movement test failed")
    end
end

local function SmoothBodies()
    local now = _worldTime or 0
    local shown = now - BODY_DELAY

    -- Секунд без нового пакета, после которых точка тела считается устаревшей.
    -- Пакеты идут по десять в секунду, так что секунда - это десять пропусков
    -- подряд: партнёр в другой комнате, а не сеть споткнулась. (Не на верхнем
    -- уровне файла: там предел в 200 объявлений почти выбран.)
    local BODY_STALE = 1.0

    for id, track in pairs(bodyTrack) do
        -- Точка, которая давно не обновлялась, тело больше не держит.
        --
        -- Замерено 27.09 в Доме: хозяин ушёл во двор, `Q` про второго перестали
        -- приходить, а последняя точка осталась - и каждый кадр тянула её героя
        -- назад. Стик доходил (`stick=30000,0`), тело дёргалось на 20-30 px и
        -- возвращалось: `SAMPLE 1914,5291 1931,5283 1941,5278 1940,5279 ...`.
        -- Нет свежей правды о теле - его ведёт свой ввод, а не память.
        local stale = now - track.t > BODY_STALE

        if CurrentRun and CurrentRun.Hero and id == CurrentRun.Hero.ObjectId then
            bodyTrack[id], Buddy.hist[id], bodyOrder[id] = nil, nil, nil
        elseif not IsPlaced(id) or stale then
            if stale and bodyMarker[id] ~= nil then
                pcall(Destroy, { Id = bodyMarker[id] })
            end
            bodyTrack[id] = nil
            bodyMarker[id] = nil
            bodyOrder[id] = nil
            Buddy.hist[id] = nil
            if id == Buddy.Id and NetUnitInput ~= nil and track.nativeAt ~= nil then
                pcall(NetUnitInput, id, track.nativeAngle or 0, 0, 0.016, true)
            end
        elseif id == Buddy.Id and NetUnitInput ~= nil and rawget(_G, "COOP_NATIVE_MOTION") ~= false then
            Buddy.NativeStep(id, track, now)
        else
            local span = track.t - track.pt
            local part = 1

            if span > 0 then
                part = (shown - track.pt) / span
                if part < 0 then part = 0 end
                if part > 2.5 then part = 2.5 end
            end

            local wantX = track.px + (track.x - track.px) * part
            local wantY = track.py + (track.y - track.py) * part

            local at = GetLocation({ Id = id })
            local marker = BodyMarker(id)

            -- Отложенный приказ `Move` (метка уже переставлена прошлым кадром).
            local pend = Buddy.pendingMove
            if pend ~= nil and pend.id == id and now > pend.at then
                Buddy.pendingMove = nil
                local okMove, errMove = pcall(Move, { Id = id, DestinationId = pend.mk, Speed = pend.speed,
                    SuccessDistance = 3, StopAtEnd = pend.final and true or nil })
                if not okMove then
                    NetLog("walk: Move failed: " .. tostring(errMove))
                end
                if pend.final then
                    local mkAt = GetLocation({ Id = pend.mk })
                    local bodyAt = GetLocation({ Id = id })
                    if Buddy.finalCount ~= nil and Buddy.finalCount <= 30 and mkAt ~= nil and bodyAt ~= nil then
                        NetLog(string.format("walk: final Move issued, marker %.0f,%.0f body %.0f,%.0f speed %.0f",
                            mkAt.X, mkAt.Y, bodyAt.X, bodyAt.Y, pend.speed))
                    end
                end
            end

            if at ~= nil and type(at.X) == "number" and id == Buddy.Id then
                Buddy.SettleCheck(id, Buddy.bodyOrder, at, now)
            end

            -- Детектор: тело сдвинулось за кадр больше чем на 25 px - в журнал
            -- с состоянием, каким бы путём это ни случилось (приказ, рывок,
            -- чужой телепорт). Пара к `jump:` выше: если рывок виден в игре,
            -- а `jump:` нет - его делает кто-то другой.
            if at ~= nil and type(at.X) == "number" then
                local was = Buddy.lastBodyAt
                if was ~= nil and was.id == id then
                    local mx, my = at.X - was.x, at.Y - was.y
                    local moved = math.sqrt(mx * mx + my * my)
                    if moved > 25 and now - was.t < 0.1 then
                        Buddy.movedCount = (Buddy.movedCount or 0) + 1
                        if Buddy.movedCount <= 400 or Buddy.movedCount % 50 == 0 then
                            NetLog(string.format("moved: %.0f px in %.0f ms, anim %s, order %s (%d)", moved,
                                (now - was.t) * 1000, tostring(GetAnimationName({ Id = id })),
                                tostring(Buddy.bodyOrder ~= nil and Buddy.bodyOrder.moving), Buddy.movedCount))
                        end
                    end
                end
                Buddy.lastBodyAt = { id = id, x = at.X, y = at.Y, t = now }
            end

            if at ~= nil and type(at.X) == "number" and marker ~= nil then
                local dx = wantX - at.X
                local dy = wantY - at.Y
                local gap = math.sqrt(dx * dx + dy * dy)

                -- Тело напарника показывается по ПУТИ владельца с задержкой
                -- (см. Buddy.PathAt): точка, скорость и сторона берутся оттуда.
                local pathFed = false
                local pv, pux, puy = 0, 0, 0
                if id == Buddy.Id then
                    local px, py, sp, ux, uy = Buddy.PathAt(id, now - Buddy.PATH_DELAY)
                    if px ~= nil then
                        local _, _, fsp, fux, fuy = Buddy.PathAt(id, now - Buddy.PATH_DELAY + 0.2)
                        wantX, wantY = px, py
                        dx, dy = wantX - at.X, wantY - at.Y
                        gap = math.sqrt(dx * dx + dy * dy)
                        pv, pux, puy = sp, ux, uy
                        if sp < 60 and (fsp or 0) > 60 then
                            -- Путь вот-вот тронется: приказ уходит заранее,
                            -- разгон тела проходит в задержке.
                            pv, pux, puy = fsp, fux, fuy
                        end
                        pathFed = true
                    end
                end

                -- Метку здесь больше НЕ двигаем. Раньше каждый кадр она
                -- переставлялась в текущую точку пути, а `Move` к метке
                -- гонится за ней, пока она жива: тело шло не по прямой вперёд,
                -- а за этой скачущей точкой - полз под углом (на стенде
                -- `ang 236` при беге строго на запад, боковой уход 130 px) и
                -- «стоял» на месте, если точка была под ним. Метка ставится
                -- только в момент приказа (ниже).

                -- Вести героя `Move` бесполезно - проверено прогоном.
                --
                -- Замер: расхождение тела между копиями 256 px в среднем и 541 в
                -- пике, клип зеркала все тридцать кадров `Stop`. Героя движок
                -- ведёт только вводом; `Move` к метке, которым водятся враги,
                -- на нём не работает вовсе. Поэтому тело снова ведут его
                -- нажатия, а сеть только подвозит по капле - ровно столько,
                -- чтобы копии не разъезжались, и мало, чтобы увидеть подъезд.
                -- Зеркало напарника ВЕДЁТСЯ `Move`-ом за меткой.
                --
                -- Телепорт скорости не даёт, и движок по нулевой скорости
                -- играет `ZagreusStop`: 02.10 в живой игре зеркало второй ехало
                -- по комнате в позе покоя, а `acts:` за 35 минут не показал ни
                -- одного `Run`. Зеркало - чистое тело из `SpawnUnit`, а не герой
                -- слота, и `Move` его водит (замер 08.09 в `Buddy.SetUp`:
                -- 1894 -> 2277 за 2 с), включая штатный бег/старт/остановку по
                -- скорости. Приказ переиздаётся, когда метка уехала или он
                -- устарел, - чаще нельзя, анимация перезапускается. Далеко
                -- (`BODY_JUMP`) - по-прежнему телепорт.
                if id == Buddy.Id and (Buddy.DEBUG_WALK or rawget(_G, "COOP_WALKDBG")) and now - (Buddy.walkLogAt or 0) >= 0.05 then
                    Buddy.walkLogAt = now
                    NetLog(string.format("walk-dbg: owner %.0f,%.0f want %.0f,%.0f body %.0f,%.0f gap %.0f v %.0f anim %s ang %.0f stuck %s order %s",
                        track.x, track.y, wantX, wantY, at.X, at.Y, gap,
                        incoming[id] ~= nil and incoming[id].speed or -1,
                        tostring(GetAnimationName({ Id = id })), GetAngle({ Id = id }) or -1,
                        tostring(Buddy.stuckUntil ~= nil and now < Buddy.stuckUntil),
                        tostring(Buddy.bodyOrder ~= nil and Buddy.bodyOrder.moving)))
                end
                -- Владелец бежит - зеркало ведёт `Move` за меткой с его скоростью;
                -- стоит - подтягиваем телепортом, как раньше. `Move` идёт
                -- поиском пути, и к точке у стены, куда зеркало не дойдёт, он
                -- разворачивает тело в обход: 03.10 на стенде зеркало
                -- металось на 150 px туда-сюда у стенки, где владелец стоял.
                local pm = incoming[id]
                local v = pm ~= nil and pm.speed or 0
                local dirX = pm ~= nil and pm.dirX or 0
                local dirY = pm ~= nil and pm.dirY or 0
                if v > 1500 then v = 0 end
                local moving = v > 30
                if pathFed then
                    v, dirX, dirY = pv, pux, puy
                    if v > 1500 then v = 0 end
                    moving = v > 60
                end
                local ord = Buddy.bodyOrder
                -- Приказ не сдвинул тело за 0,3 с (оно упёрлось: телепорт мог
                -- поставить его в стену, куда `Move` не выводит) - 0,6 с
                -- подтягиваем телепортом, потом пробуем снова.
                if ord ~= nil and ord.moving and not ord.checked and now - ord.at >= 0.6 then
                    ord.checked = true
                    local fx, fy = at.X - ord.fromX, at.Y - ord.fromY
                    if fx * fx + fy * fy < 225 then
                        Buddy.stuckUntil = now + 0.6
                        Buddy.bodyOrder = nil
                        ord = nil
                        Buddy.stuckCount = (Buddy.stuckCount or 0) + 1
                        if Buddy.stuckCount <= 10 or Buddy.stuckCount % 100 == 0 then
                            NetLog("walk: the partner's body did not move on the order, teleporting for a while (" ..
                                Buddy.stuckCount .. ")")
                        end
                    end
                end
                local stuck = Buddy.stuckUntil ~= nil and now < Buddy.stuckUntil and now >= Buddy.stuckUntil - 0.6
                if id == Buddy.Id and gap <= BODY_JUMP and not stuck and (moving or (ord ~= nil and ord.moving)) then
                    if not moving and ord ~= nil and ord.final and ord.pathEnd ~= nil
                        and now < ord.pathEnd + 0.35 and gap < 80 then
                        -- Путь кончился, тело ещё договаривает последний
                        -- приказ: не трогаем (Stop и телепорт тут - тот самый
                        -- рывок на остановке).
                    elseif not moving then
                        -- Остановился: Move глохнет сам у метки, доводит телепорт.
                        pcall(Stop, { Id = id })
                        if ord ~= nil and ord.speed ~= nil and GetBaseDataValue ~= nil then
                            -- Скорость тела возвращается к штатной.
                            local ok, base = pcall(GetBaseDataValue, { Type = "Unit", Name = "_PlayerUnit", Property = "Speed" })
                            if ok and type(base) == "number" then
                                pcall(SetUnitProperty, { Id = id, DestinationId = id, Property = "Speed", Value = base })
                            end
                        end
                        Buddy.bodyOrder = nil
                    else
                        -- Точка с упреждением на 0,8 с: тело идёт к ней одним
                        -- приказом, а не догоняет текущую.
                        local behind = (wantX - at.X) * dirX + (wantY - at.Y) * dirY
                        local side = (wantX - at.X) * (-dirY) + (wantY - at.Y) * dirX
                        -- ОДИН приказ на весь пробег (03.10, walk-dbg на второй
                        -- машине): каждый новый `Move` гасит разгон - тело
                        -- замирает на 0,15-0,25 с и клип идёт `Stop`/`Start`.
                        -- Метка ставится далеко впереди по бегу; скорость
                        -- подгоняется на лету свойством юнита, а новый приказ -
                        -- только на развороте, потере цели или раз в 4 с.
                        -- Метка на 300+ px впереди по пути, а не на 900: тело,
                        -- стоявшее сбоку от пути (на стенде 28-45 px), успевает
                        -- вернуться на линию, а не бежит параллельно до конца.
                        local lead = 900
                        local tx = wantX + dirX * lead
                        local ty = wantY + dirY * lead
                        -- Скорость приказа - скорость владельца, без добавки за
                        -- отставание: добавка по шумной оценке и давала 0 / 530 /
                        -- 80 / 120 px/s у зеркала при ровных 530 у владельца
                        -- (замер 03.10 на двух машинах). Отставание выбирают
                        -- поправки ниже.
                        -- Отставание/опережение (в px) гасится за ~0,4 с
                        -- добавкой к скорости приказа, в пределах 0,6-1,5 от
                        -- скорости владельца, чтобы шум оценки не раскачивал.
                        -- Вперёд пути тело тормозит сильнее, чем отстающее
                        -- разгоняется: на остановке пути оно не должно
                        -- проскакивать точку (перелёт 44 px, потом телепорт).
                        local speed = math.min(1400, math.max(60,
                            math.max(v * 0.25, math.min(v * 1.5, v + behind * 4))))
                        -- Приказ переиздаётся РЕДКО. Чаще 0,3 с тело не успевает
                        -- разогнаться: на стенде при приказах каждые 0,12 с зеркало
                        -- ползло со скоростью ~50 px/s при 540 у владельца и
                        -- играло `Stop`. Раньше срока - только при развороте.
                        local settling = ord ~= nil and ord.final
                        local turned = ord ~= nil and ord.moving and not settling
                            and (dirX * ord.dirX + dirY * ord.dirY) < 0.8
                        local lost = ord ~= nil and ord.moving and not settling and now - ord.at > 0.5
                            and (math.abs(side) > 120 or behind < -200)
                        local fresh = ord == nil or not ord.moving or now < ord.at
                            or now - ord.at > 4 or turned or lost
                            or (settling and ord.pathEnd ~= nil and now >= ord.pathEnd)
                        -- Владелец уже встал, а путь ещё идёт: последний заход -
                        -- приказ в КОНЕЧНУЮ точку со скоростью, чтобы прийти в
                        -- неё в тот момент, когда путь дойдёт (Buddy.StopTime +
                        -- задержка). Тело садится само, без телепорта на остановке
                        -- (оставшиеся 22 из 34 скачков на стенде 03.10).
                        if not fresh and not settling and pm ~= nil and pm.speed == 0 then
                            local ex, ey = track.x, track.y
                            local tstop = Buddy.StopTime(id) or now
                            -- Приходим на 0,12 с раньше, чем путь дойдёт: стенд
                            -- 03.10 - телепорт на остановке 22-33 px, тело не
                            -- успевало.
                            local left = math.max(0.15, tstop + Buddy.PATH_DELAY - 0.12 - now)
                            local ddx, ddy = ex - at.X, ey - at.Y
                            local fs = math.min(1400, math.max(60, math.sqrt(ddx * ddx + ddy * ddy) / left))
                            -- Метка другая, чем у идущего приказа: `Move` к тому же
                            -- объекту, что уже ведёт тело, движок не перенацеливает
                            -- (тело пробегало конечную точку на 74 px и стояло
                            -- на новой метке, не доехав/перелетев).
                            local mkEnd = Buddy.NextMarker(id) or marker
                            local markerEnd = GetLocation({ Id = mkEnd })
                            if markerEnd ~= nil and type(markerEnd.X) == "number" then
                                pcall(Teleport, { Id = mkEnd, DestinationId = mkEnd,
                                    OffsetX = ex - markerEnd.X, OffsetY = ey - markerEnd.Y })
                                -- SuccessDistance по умолчанию 32 px: `Move` считает
                                -- приказ выполненным за 32 px до метки и глохнет -
                                -- ровно эти 32 px и были «рывком на остановке».
                                -- Приказ уходит на СЛЕДУЮЩЕМ кадре: `Move` берёт
                                -- положение метки в момент вызова, а перенос метки
                                -- этим же кадром ещё не виден - тело шло к ПРОШЛОМУ
                                -- месту метки (стенд 03.10: пробег конечной точки на
                                -- 74 px при приказе «встать в ней»).
                                Buddy.pendingMove = { id = id, mk = mkEnd, speed = fs, at = now, final = true }
                                Buddy.finalCount = (Buddy.finalCount or 0) + 1
                                if Buddy.finalCount <= 60 then
                                    NetLog(string.format("walk: final approach to %.0f,%.0f from %.0f,%.0f speed %.0f in %.2f s (%d)",
                                        ex, ey, at.X, at.Y, fs, left, Buddy.finalCount))
                                end
                                ord.final = true
                                ord.ex, ord.ey = ex, ey
                                ord.pathEnd = tstop + Buddy.PATH_DELAY
                                ord.checked = true
                                ord.speed = fs
                                settling = true
                            end
                        end
                        if not fresh and not settling and math.abs(speed - (ord.speed or speed)) > 25 then
                            -- Тот же приказ, другая скорость: без перезапуска шага.
                            pcall(SetUnitProperty, { Id = id, DestinationId = id, Property = "Speed", Value = speed })
                            ord.speed = speed
                        end
                        if fresh then
                            local mk = Buddy.NextMarker(id) or marker
                            local markerNow = GetLocation({ Id = mk })
                            if markerNow ~= nil and type(markerNow.X) == "number" then
                                pcall(Teleport, { Id = mk, DestinationId = mk,
                                    OffsetX = tx - markerNow.X, OffsetY = ty - markerNow.Y })
                            end
                            Buddy.pendingMove = { id = id, mk = mk, speed = speed, at = now }
                            Buddy.bodyOrder = { x = tx, y = ty, at = now, moving = true, dirX = dirX, dirY = dirY,
                                fromX = at.X, fromY = at.Y, v = v, speed = speed }
                            Buddy.bodyOrders = (Buddy.bodyOrders or 0) + 1
                            if Buddy.DEBUG_WALK or Buddy.bodyOrders <= 12 or Buddy.bodyOrders % 300 == 0 then
                                NetLog(string.format("walk: led the partner to %.0f,%.0f gap %.0f speed %.0f (%d)",
                                    tx, ty, gap, speed, Buddy.bodyOrders))
                            end
                        end
                        -- Отставание больше 120 px (разгон и первый приказ
                        -- съедают ~0,4 с на бегу) подтягиваем небольшими
                        -- шагами вдоль бега: приказ идёт своим чередом, походка
                        -- не рвётся.
                        -- Поправка вдоль бега в обе стороны, со скоростью не
                        -- выше 240 px/s (за кадр - по времени кадра, а не
                        -- фиксированный шаг): отстал больше чем на 30 px -
                        -- подталкиваем вперёд, убежал вперёд - возвращаем.
                        -- ТЕЛЕПОРТ ТЕЛА ПОД ПРИКАЗОМ `Move` ЕГО ОТМЕНЯЕТ.
                        --
                        -- Замер 03.10, кадр за кадром на обеих машинах: у
                        -- зеркала шаги 8,1,8,1 px (половина кадров стоит) или
                        -- «разгон, 0 0 0, прыжок на 30-56 px», а клип
                        -- переключается `Start`/`Stop` каждые 70-100 мс - это и
                        -- есть «дёргается». Свой герой идёт ровно (9 px за
                        -- кадр, разброс 23%). Поправки, подталкивавшие тело
                        -- вперёд-назад каждый кадр, и сбрасывали приказ. Теперь
                        -- отставание выбирается скоростью приказа (он
                        -- переиздаётся каждые 0,35 с), а телепорт остаётся
                        -- только для большой ошибки.
                        if math.abs(behind) > 160 and not settling then
                            local step = (behind > 0 and 1 or -1) * math.min(math.abs(behind) - 120, 60)
                            Buddy.BodyTeleport(id, dirX * step, dirY * step, "far-behind", gap, v)
                        end
                    end
                elseif gap > (moving and 0.5 or 8) then
                    -- Стоящего владельца не подтягиваем по пикселю за кадр: его
                    -- точки приходят целыми, и ползущая поправка каждый кадр
                    -- сдвигала тело на доли пикселя - движок видел шаг и играл
                    -- то старт, то стоп (дрожь в покое, 03.10). До 8 px тело
                    -- не трогаем, дальше - одним переносом.
                    local why
                    if gap > BODY_JUMP then
                        dx = track.x - at.X
                        dy = track.y - at.Y
                        why = "jump"
                    elseif not moving then
                        -- к точке пути (dx, dy уже посчитаны к ней), а не к
                        -- самой свежей: свежая может быть впереди пути
                        dx = wantX - at.X
                        dy = wantY - at.Y
                        why = stuck and "stuck-rest" or "rest-snap"
                    elseif gap > BODY_CATCH then
                        dx = (track.x - at.X) * 0.5
                        dy = (track.y - at.Y) * 0.5
                        why = stuck and "stuck-catch" or "catch"
                    else
                        local step = math.min(gap * BODY_SHARE, BODY_CREEP)
                        dx = dx / gap * step
                        dy = dy / gap * step
                        why = "creep"
                    end

                    Buddy.BodyTeleport(id, dx, dy, why, gap, v)
                end
            end
        end
    end
    Buddy.smoothAt = now
end

local function Correct(id, x, y, now, share, cap)
    if id == nil or x == nil or y == nil or not IsPlaced(id) then
        return
    end

    local at = GetLocation({ Id = id })
    if at == nil or type(at.X) ~= "number" then
        return
    end

    -- Упреждение здесь больше не нужно и вредно.
    --
    -- Оно было нужно, пока мы гнались за телом поправками: без него коррекция
    -- всю дорогу тянула назад, на задержку сети. Теперь тело ставится по
    -- буферу с задержкой показа, то есть отставание встроено в сам способ, а
    -- добавленное сверху упреждение только гнало бы тело вперёд хозяина.
    --
    -- Сам шаг тоже не здесь: пакет кладёт точку в буфер, а ставит тело
    -- SmoothBodies - каждый кадр.
    AimBody(id, x, y, now)
end

-- Приём врагов с машины хозяина.
--
-- Локальный ИИ у зеркальных врагов гасится - иначе их ведут два ума сразу и
-- тела дерутся. Гасить надо не флагом: IsAIActive проверяется в начале каждой
-- итерации цикла ИИ, то есть врагу дадут доиграть шаг. Чужой кооп-мод для
-- перезапуска ИИ делает ровно это - убивает поток по тегу и снимает ожидание
-- (EnemyAiHooks.lua:103-106), тем же и пользуемся.
local aiSilenced = {}
aiSilencedIds = aiSilenced

-- Врага тянем сильно: за ним никто не бежит, кроме нас. При десяти пакетах в
-- секунду это до 600 px/s подтяжки - быстрее, чем ходит любой рядовой враг.
local ENEMY_SHARE = 0.6
local ENEMY_STEP = 60

-- Зеркальный враг ВЕДЁТСЯ, а не переставляется.
--
-- Заказчик: «анимации говно как будто в 24 кадра враги двигаются у второго
-- игрока». Так и было: тело двигали `Teleport`-ом на долю ошибки каждый пакет,
-- а `Teleport` локомоцию не запускает вовсе - ни шага, ни разворота, только
-- перенос точки. Между пакетами тело стоит - получается лесенка.
--
-- Для тел игроков это в проекте уже разобрано: локомоцию
-- (`StartGraphic`/`MoveGraphic`) запускает только `Move({ DestinationId })`,
-- то есть тело надо ВЕСТИ за меткой. Метка - `InvisibleTarget` (движок
-- использует её так же, 41 место в скриптах игры): ставим её в присланную
-- точку, враг идёт к ней сам, своей походкой и своей анимацией.
--
-- Скачок остаётся страховкой: отстал больше ENEMY_SNAP - догонять пешком
-- бессмысленно.
local ENEMY_SNAP = 220   -- px; дальше этого зеркало переносим, а не ведём
local ENEMY_STILL = 6    -- px; ближе этого присланная точка считается стоячей
local ENEMY_CLOSE = 20   -- px; пока дальше - ведём, даже если хозяин уже стоит
local ENEMY_NUDGE = 5       -- px; невидимая подтяжка в момент нового приказа
local ENEMY_NUDGE_FROM = 45 -- px; ближе этого не подтягиваем вовсе
local ENEMY_DRIFT = 2       -- px; расхождение, которое во время удара уже правим
-- px за пакет во время удара. Восьми не хватало: удар вроде HeavyMelee - это
-- рывок, и зеркало, проигрывая его штатным оружием, уезжает вперёд само.
-- Замерено по парным кадрам, снятым в один и тот же миг: на 18-20-м кадре
-- клиент обгонял хозяина на 48-68 px, потом возвращался - это и видно как
-- дёрганье после удара. Держим тело у хозяйской точки всю атаку.
local ENEMY_ACT_NUDGE = 25
local ENEMY_RETARGET = 45   -- px; насколько должна уехать цель, чтобы дать новый приказ
local ENEMY_REORDER = 0.35  -- секунд; чаще этого приказы не переиздаются

local enemyOrder = {}
local enemyBodyAt = {}
local enemyStill = {}

local enemyMarker = {}
local enemyAimedAt = {}
local enemyWalking = {}

-- Зеркальный враг больше не «ведётся», а ПОКАЗЫВАЕТСЯ.
--
-- Разбор - findings/показ-зеркального-врага.md. Ведение `Move` к невидимой
-- метке плюс догоняющие подтяжки давали дёрганье принципиально: приказы идут
-- 30 раз в секунду, кадров втрое больше, и между пакетами тело то стоит, то
-- бежит к точке, которую хозяин уже покинул; поверх ложились подтяжки и
-- собственные рывки атак (замерено: обгон на 48-68 px, потом откат на 16).
--
-- Чужие моды делают иначе: у Tilted Evolution для чужих тел есть буфер точек
-- `InterpolationComponent`, у Valve - `cl_interp` 0.1 c, то есть клиент
-- показывает не «сейчас», а прошлое между двумя пришедшими снимками. Скорость
-- при этом не передают вовсе - она выводится из разницы точек.
--
-- Здесь так же: держим два последних снимка и КАЖДЫЙ кадр ставим тело туда, где
-- хозяин был ENEMY_DELAY назад.
local enemyTrack = {}

-- Задержка показа. Сто миллисекунд Valve для нашего случая много: канал
-- локальный, зато враги делают резкие рывки, и замер дал отставание до 98 px в
-- момент рывка. Половина - компромисс: буфер ещё гасит неровность пакетов, а
-- отставание вдвое меньше.
local ENEMY_DELAY = 0.05
local ENEMY_JUMP = 400     -- px; дальше этого не сглаживаем, а переносим разом
local ENEMY_AHEAD = 2.5    -- сколько интервалов позволено пройти вперёд по
                           -- последнему вектору, когда пакет опоздал
local ENEMY_CATCH = 30     -- px; дальше этого догоняем свежую точку, а не прошлое

local function RecordEnemyPoint(id, x, y, now)
    if id == nil or x == nil or y == nil then
        return
    end

    local track = enemyTrack[id]

    if track == nil then
        enemyTrack[id] = { px = x, py = y, pt = now - 0.033, x = x, y = y, t = now }
        return
    end

    -- Пакет с той же меткой времени буфер не двигает: интервал стал бы нулевым.
    if now <= track.t then
        track.x = x
        track.y = y
        return
    end

    track.px = track.x
    track.py = track.y
    track.pt = track.t
    track.x = x
    track.y = y
    track.t = now
end

-- Зовётся каждый кадр из насоса - в этом и плавность.
local function ShowEnemies()
    if Role() ~= "client" or CurrentRun == nil then
        return
    end

    local now = _worldTime or 0
    local shown = now - ENEMY_DELAY

    for id, track in pairs(enemyTrack) do
        if not IsPlaced(id) then
            enemyTrack[id] = nil
        else
            local span = track.t - track.pt
            local part = 1

            if span > 0 then
                part = (shown - track.pt) / span
                if part < 0 then part = 0 end
                -- Небольшой ход вперёд допустим: пакет мог опоздать, и лучше
                -- продолжить движение, чем замереть. Дальше половины интервала
                -- не уходим, иначе тело обгонит хозяина - ровно то, что было.
                if part > ENEMY_AHEAD then part = ENEMY_AHEAD end
            end

            local wantX = track.px + (track.x - track.px) * part
            local wantY = track.py + (track.y - track.py) * part

            local at = GetLocation({ Id = id })
            if at ~= nil and type(at.X) == "number" then
                local dx = wantX - at.X
                local dy = wantY - at.Y
                local gap = math.sqrt(dx * dx + dy * dy)

                if gap > 0.5 then
                    if gap > ENEMY_JUMP then
                        dx = track.x - at.X
                        dy = track.y - at.Y
                    elseif gap > ENEMY_CATCH then
                        -- Догон на рывке.
                        --
                        -- В ровной ходьбе показ прошлого держит зеркало в
                        -- 0-4 px от хозяина (замерено). Но рывок атаки уносит
                        -- хозяина на 43 px за кадр, и буфер честно повторяет это
                        -- с опозданием в три кадра - до 65 px отставания.
                        -- Поэтому при большом расхождении целимся не в прошлое,
                        -- а в самую свежую точку, и проходим половину пути за
                        -- кадр: рывок отрабатывается за два-три кадра и без
                        -- скачка.
                        dx = (track.x - at.X) * 0.5
                        dy = (track.y - at.Y) * 0.5
                    end

                    pcall(Teleport, { Id = id, DestinationId = id, OffsetX = dx, OffsetY = dy })
                end
            end
        end
    end
end

local function DropEnemyMarkers()
    for id, marker in pairs(enemyMarker) do
        pcall(Destroy, { Id = marker })
        enemyMarker[id] = nil
    end

    for id in pairs(enemyAimedAt) do enemyAimedAt[id] = nil end
    for id in pairs(enemyWalking) do enemyWalking[id] = nil end
    for id in pairs(enemyOrder) do enemyOrder[id] = nil end
    for id in pairs(enemyBodyAt) do enemyBodyAt[id] = nil end
    for id in pairs(enemyStill) do enemyStill[id] = nil end
    for id in pairs(enemyTrack) do enemyTrack[id] = nil end
end

local function DriveEnemy(enemy, x, y, acting)
    local id = enemy.ObjectId
    if id == nil or x == nil or y == nil or not IsPlaced(id) then
        return
    end

    local marker = enemyMarker[id]
    if marker == nil then
        local ok, spawned = pcall(SpawnObstacle, {
            Name = "InvisibleTarget",
            Group = "Standing",
            DestinationId = id,
            OffsetX = 0,
            OffsetY = 0,
        })

        if not ok or spawned == nil then
            return
        end

        marker = spawned
        enemyMarker[id] = marker
    end

    -- Метку переставляем скачком - ей анимация не нужна. Это единственное
    -- место, где скачок уместен.
    local markerAt = GetLocation({ Id = marker })
    if markerAt ~= nil and type(markerAt.X) == "number" then
        Teleport({ Id = marker, DestinationId = marker, OffsetX = x - markerAt.X, OffsetY = y - markerAt.Y })
    end

    local body = GetLocation({ Id = id })
    if body == nil or type(body.X) ~= "number" then
        return
    end

    -- Стоит ли тело НА САМОМ ДЕЛЕ.
    --
    -- Флага «мы отдали Move» для этого мало: приказ отдан, а тело уже доехало и
    -- стоит. Именно из-за этой разницы зеркало залипало в ударе - клип атаки не
    -- снимался, потому что тело числилось идущим. Смотрим на факт: сдвинулось
    -- ли оно с прошлого пакета.
    local seen = enemyBodyAt[id]
    enemyStill[id] = seen ~= nil and math.abs(body.X - seen.x) < 1 and math.abs(body.Y - seen.y) < 1
    enemyBodyAt[id] = { x = body.X, y = body.Y }

    local gap = math.sqrt((x - body.X) ^ 2 + (y - body.Y) ^ 2)

    if gap > ENEMY_SNAP then
        Teleport({ Id = id, DestinationId = id, OffsetX = x - body.X, OffsetY = y - body.Y })
        enemyWalking[id] = false
        return
    end

    -- Действующего врага не ведём вовсе: походка от `Move` перебивала бы клип
    -- удара. Место правится подтяжкой - мелко и без приказов движения.
    if acting then
        if enemyWalking[id] then
            pcall(Stop, { Id = id })
            enemyWalking[id] = false
            enemyOrder[id] = nil
        end

        -- Во время удара подтягиваем КАЖДЫЙ пакет, а не только когда отстали
        -- сильно.
        --
        -- Заказчик: «вижу дёрганья после удара на экране второго игрока». Так и
        -- было: пока играл удар, тело стояло, хозяйский враг за это время
        -- уезжал на десятки пикселей, а после удара всё это расстояние
        -- закрывалось разом - ведением вдогонку, а то и скачком. Мелкая
        -- поправка на каждом пакете (30 в секунду) держит зеркало у цели всю
        -- атаку, и догонять после неё уже нечего.
        if gap > ENEMY_DRIFT then
            local step = math.min(gap * 0.30, ENEMY_ACT_NUDGE)
            Teleport({
                Id = id,
                DestinationId = id,
                OffsetX = (x - body.X) / gap * step,
                OffsetY = (y - body.Y) / gap * step,
            })
        end

        enemyAimedAt[id] = { x = x, y = y }
        return
    end

    local was = enemyAimedAt[id]
    local moved = was == nil or math.sqrt((x - was.x) ^ 2 + (y - was.y) ^ 2) >= ENEMY_STILL
    enemyAimedAt[id] = { x = x, y = y }

    -- Ход переиздаётся и тогда, когда хозяйский враг УЖЕ стоит, а зеркало не
    -- дошло. Замерено: зеркало догоняло 200 px ровными шагами по 10 px за 50 мс
    -- и встало в сотне пикселей от цели - присланная точка перестала меняться, и
    -- нового приказа не было. Сто пикселей видно глазом, поэтому ведём, пока не
    -- сойдёмся ближе ENEMY_CLOSE.
    -- Приказ переиздаётся РЕДКО, а не каждый пакет.
    --
    -- Заказчик: «анимации врага не совпадают, он дёргается». Так и было: на
    -- каждый пакет звался `Stop`, а он обрывает начатую походку. Тридцать
    -- обрывов в секунду - это и есть дёрганье; вдобавок туда же ложилась
    -- подтяжка `Teleport` каждый пакет, то есть тело ещё и подпрыгивало.
    --
    -- Теперь: пока враг идёт к той же точке, его не трогают вовсе. Новый приказ
    -- - только если цель заметно уехала (ENEMY_RETARGET) или прошло REORDER
    -- секунд. `Stop` перед `Move` нужен лишь тогда, когда тело доехало и
    -- заглохло (в граблях проекта: доехавшее тело следующий приказ игнорирует),
    -- то есть когда оно между пакетами не сдвинулось.
    --
    -- Имена здесь латиницей не для красоты: идентификаторы в Lua только ASCII,
    -- и кириллическое имя переменной - синтаксическая ошибка. Файл после такой
    -- правки не грузится ЦЕЛИКОМ и молча: мод не пишет ни строки в лог, окна
    -- остаются без роли в заголовке, обе копии выглядят «зависшими на
    -- загрузке». Ровно так и вышло - два запуска по семь минут ушли впустую.
    local now = _worldTime or 0
    local order = enemyOrder[id]
    local farOff = order == nil or math.sqrt((x - order.x) ^ 2 + (y - order.y) ^ 2) >= ENEMY_RETARGET
    local longAgo = order == nil or (now - order.t) >= ENEMY_REORDER or now < order.t
    local stalled = order ~= nil and math.abs(body.X - order.bx) < 1 and math.abs(body.Y - order.by) < 1

    if (moved or gap > ENEMY_CLOSE) and (farOff or longAgo) then
        if stalled then
            pcall(Stop, { Id = id })
        end

        pcall(Move, { Id = id, DestinationId = marker })
        enemyWalking[id] = true
        enemyOrder[id] = { x = x, y = y, t = now, bx = body.X, by = body.Y }

        -- Ходьбой хвост не закрывается в принципе: зеркало идёт своей скоростью
        -- за меткой, которая едет с той же скоростью впереди. Поэтому поверх
        -- ходьбы - подтяжка, но ТОЛЬКО в момент нового приказа и только когда
        -- отставание уже заметно глазом. Каждый пакет её давать нельзя - это и
        -- было второй половиной дёрганья.
        if gap > ENEMY_NUDGE_FROM then
            local step = math.min(gap * 0.25, ENEMY_NUDGE)
            Teleport({
                Id = id,
                DestinationId = id,
                OffsetX = (x - body.X) / gap * step,
                OffsetY = (y - body.Y) / gap * step,
            })
        end
    elseif enemyWalking[id] and gap < ENEMY_STILL then
        pcall(Stop, { Id = id })
        enemyWalking[id] = false
    end
end

DropEnemyMarkersRef = DropEnemyMarkers

-- Ходовые клипы поверх ведения не ставим.
--
-- Пока тело ведётся `Move`, походку играет сам движок. Присланный «бег»,
-- поставленный поверх, начинается с первого кадра каждый пакет - это и есть
-- дрожь. Для тел игроков это уже сделано (IsLocomotion), у врагов имена свои,
-- поэтому смотрим на суть имени.
local function IsEnemyLocomotion(clip)
    if clip == nil then
        return false
    end

    return string.find(clip, "Idle") ~= nil or string.find(clip, "Run") ~= nil
        or string.find(clip, "Move") ~= nil or string.find(clip, "Walk") ~= nil
end

local function SilenceAI(enemy)
    local id = enemy.ObjectId
    if id == nil or aiSilenced[id] then
        return
    end

    aiSilenced[id] = true

    if enemy.AIThreadName ~= nil and killTaggedThreads ~= nil then
        killTaggedThreads(enemy.AIThreadName)
    end

    if enemy.AINotifyName ~= nil and killWaitUntilThreads ~= nil then
        killWaitUntilThreads(enemy.AINotifyName)
    end

    Stop({ Id = id })
end

-- Ещё пара счётчиков, сведённых в таблицу ради лимита на локальные переменные
-- (200 на файл, и мы в него уже упирались).
local enemyStats = { seen = 0, missing = 0 }

-- Урон второго игрока по врагу.
--
-- Враги принадлежат хосту: он их считает, вторая копия показывает. Значит удар,
-- нанесённый на второй копии, там же и остаётся, а следующий пакет от хоста
-- возвращает врагу здоровье обратно. На экране это ровно то, что описал
-- заказчик: «бью, а урон не проходит».
--
-- Разбор путей урона - в findings/урон-и-смерть.md. Оттуда три вещи, которые
-- определяют эту правку:
--
--   * Единая точка - Damage (Combat.lua:723), а не OnHit. Взрывы, доты, дары и
--     таймер биома зовут Damage напрямую, минуя OnHit целиком, поэтому хук
--     форка на OnHit покрывает только удары и снаряды.
--   * Kill (Combat.lua:3043) нужен отдельно: часть добиваний идёт мимо урона.
--   * Дедупликация обязана быть своя. В движке её нет: DamageEnemy безусловно
--     вычитает здоровье (Combat.lua:880), а флаг IsDead от гонки локального и
--     сетевого применения не спасает - между ними round-trip, и оба вызова
--     успевают пройти проверку.
-- Смерть игрока в комнате: прямой путь закрыт движком.
--
-- Разведка по исходникам игры (записана в findings/смерть-игрока.md): после
-- `KillHero` идёт `HandleDeath` (`DeathLoop.lua:47-108`), а он безусловно
-- заканчивается `LoadMap({ Name = "DeathArea" })` (`DeathLoop.lua:107`) -
-- комната ВЫГРУЖАЕТСЯ. Вернуть телу место в ней нечем: `SetupHeroObject`
-- (`RoomManager.lua:2239`) новое тело не создаёт, а привязывает Lua к уже
-- размещённому на карте `_PlayerUnit`, и в покинутой комнате его нет.
--
-- Единственный штатный путь «упал и остался в комнате» в самой игре - Последний
-- вздох: `CheckLastStand` (`Combat.lua:1444`) зовётся из `Damage`
-- (`Combat.lua:799`) ДО ветки смерти, лечит и возвращает true, и `Damage`
-- выходит, не дойдя до `Kill`/`KillHero`. То есть герой не умирает вовсе.
--
-- Поэтому и мы работаем на входе в смерть, а не после неё: смертельный удар по
-- СВОЕМУ герою при живом партнёре не убивает, а роняет - две секунды без
-- управления и неуязвимости, потом подъём с третью здоровья. Комната при этом
-- не выгружается, тело никуда не девается, и копии не разъезжаются по разным
-- картам.
--
-- Если партнёр по сети тоже мёртв - ничего не перехватываем: забег кончается
-- честно, как в игре.
local downs = 0

-- Здоровье партнёра, каким его прислала его же копия. Объявлено здесь, а не у
-- приёмника пакета, потому что читают его и обёртка урона (выше по файлу), и
-- защита смерти (ниже): в Lua объявленная позже локальная переменная для
-- написанной раньше функции не существует вовсе - там будет молчаливый nil.
local partnerHealth = nil

-- Лежит ли партнёр, живёт в roomSync: предел Lua - 200 локальных на файл, и
-- своя переменная его переполняла (201, файл молча не грузился).
-- Лежащий партнёр НЕ считается живым.
--
-- Иначе забег не кончается никогда, и прогресс некому засчитывать: замерено -
-- оба героя в комнате с `hp=0 dead=true`, `KillHero` вызвана и ничего не
-- сделала, `runs=0`. Причина в том, что упавшему ставится `Health = 1`, а
-- партнёр видит единицу и считает его живым - значит и сам падает вместо
-- смерти. Замкнутый круг: спасают друг друга бесконечно.
--
-- Теперь падение объявляется отдельно от здоровья: пока партнёр лежит, свой
-- смертельный удар проходит штатно, забег заканчивается, и каждая копия пишет
-- свой прогресс в своё сохранение.
local function PartnerIsAliveOnTheNetwork()
    return partnerHealth ~= nil and partnerHealth > 0 and not roomSync.partnerDowned
end

-- Враги видят обоих игроков и в полтора раза крепче.
--
-- Заказчик 03.10: «монстры не агрятся на второго игрока вообще: они его не
-- видят, бегут только за хостом и бьют только хоста» и «сильнее всех монстров
-- в полтора раза - вдвоём проходить легче».
--
-- Цель врага игра берёт у `CurrentRun.Hero` - в одном месте (`GetTargetId`,
-- `EnemyAI.lua:4103`) и ещё в полутора десятках вызовов прямо: `Move`,
-- `NotifyWithinDistance`, `AngleTowardTarget`, `GetDistance`,
-- `FireWeaponFromUnit` с `DestinationId = currentRun.Hero.ObjectId`. Зеркало
-- второй - живое тело на карте хозяина, и подменой на уровне этих вызовов
-- (не врага, а его запроса про героя) цель выбирается ближайшая из двух; сам
-- ИИ и его данные не трогаются. Враги живут только у хозяина (у второй ИИ
-- погашен), выстрелы едут к ней точкой прицела (`F`) - то есть по зеркалу она
-- получит удар у себя, по своему герою.
Buddy.ENEMY_HEALTH = 1.5
Buddy.enemyPicks = {}

-- Stealth is explicit HadesShieldShout state. Visual alpha is not AI state.
function Buddy.ClearPeerCloak()
    local state=Buddy.peerCloak
    if not state then return true end
    Buddy.peerCloak=nil
    state.hero.Invisible=false
    if CurrentRun and state.room==CurrentRun.CurrentRoom and IsPlaced(state.mark) then
        Destroy({Id=state.mark,CoopNetEcho=true})
    end
    Buddy.enemyPicks={}
    return true
end

function Buddy.PeerCloak(hero,active)
    if not active then return Buddy.ClearPeerCloak() end
    local state=Buddy.peerCloak
    if state and state.hero==hero and state.room==CurrentRun.CurrentRoom and IsPlaced(state.mark) then return true end
    Buddy.ClearPeerCloak()
    local mark=SpawnObstacle({Name="InvisibleTarget",Group="Scripting",DestinationId=hero.ObjectId,CoopNetEcho=true})
    if not mark or not IsPlaced(mark) then return false end
    Buddy.peerCloak={hero=hero,room=CurrentRun.CurrentRoom,mark=mark}
    hero.Invisible=true
    Buddy.enemyPicks={}
    -- Match the game's interruption when a local hero disappears. The host
    -- owns enemy AI, so the client's vanilla interruption alone has no effect.
    if Role()=="host" then
        for _,enemy in pairs(ActiveEnemies or {}) do
            if not enemy.SkipModifiers then
                FinishTargetMarker(enemy)
                local data=WeaponData[enemy.WeaponName]
                if data and not data.BlockInterrupt then enemy.ForcedWeaponInterrupt=enemy.WeaponName end
                notifyExistingWaiters(enemy.AINotifyName)
                SetThreadWait(enemy.AIThreadName,0.1)
                thread(OnInvisStartPresentation,enemy)
            end
        end
    end
    return true
end

function Buddy.PumpPeerCloak()
    local state=Buddy.peerCloak
    if state and (not CurrentRun or state.room~=CurrentRun.CurrentRoom
        or rawget(CurrentRun,"Hero2")~=state.hero or state.hero.IsDead
        or not IsPlaced(state.hero.ObjectId) or (Role()~="host" and Role()~="client")) then
        Buddy.ClearPeerCloak()
    end
    local hero=CurrentRun and rawget(CurrentRun,"Hero2")
    if not hero or not hero.ObjectId or hero.IsDead or not IsPlaced(hero.ObjectId)
        or (Role()~="host" and Role()~="client") then return end
    -- Base-active self effects are created by the real mirrored shout weapon;
    -- they do not necessarily emit an E3 apply. Read their native existence.
    if HasEffect({Id=hero.ObjectId,EffectName="HadesShieldShout"}) then
        Buddy.PeerCloak(hero,true)
    elseif Buddy.peerCloak then Buddy.ClearPeerCloak() end
end

function Buddy.ResetPeerCloak()
    local hero=CurrentRun and rawget(CurrentRun,"Hero2")
    Buddy.ClearPeerCloak()
    if hero and hero.ObjectId and IsPlaced(hero.ObjectId) then
        ClearEffect({Id=hero.ObjectId,Names={"HadesShieldShout","HadesShieldShoutSpeed","HadesShieldShoutInvincible"},CoopNetEcho=true})
    end
end

function Buddy.PlayerAim(hero,isPeer)
    if not hero or not hero.ObjectId or hero.IsDead or not IsPlaced(hero.ObjectId) then return nil end
    if not hero.Invisible then return hero.ObjectId,false end
    local mark
    if isPeer then
        local state=Buddy.peerCloak
        if state and state.hero==hero and state.room==CurrentRun.CurrentRoom then mark=state.mark end
    else mark=CurrentRun.CurrentRoom.InvisTargetId end
    if mark and IsPlaced(mark) then return mark,true end
    return nil,true
end

function Buddy.EnemyTarget(enemyId)
    local hero=MyHero()
    if not hero or not CurrentRun or not CurrentRun.CurrentRoom then return nil end
    local mate=rawget(CurrentRun,"Hero2")
    local first,firstHidden=Buddy.PlayerAim(hero,false)
    local second,secondHidden
    if PartnerIsAliveOnTheNetwork() then second,secondHidden=Buddy.PlayerAim(mate,true) end
    -- A disappearing player must not remain selected during the hysteresis.
    if first and not firstHidden and (not second or secondHidden) then return first end
    if second and not secondHidden and (not first or firstHidden) then return second end
    if not first then return second end
    if not second then return first end
    local now=_worldTime or 0
    local rec=Buddy.enemyPicks[enemyId]
    if rec and (rec.id==first or rec.id==second) and now>=rec.at and now-rec.at<1.5 then return rec.id end
    local d1=Buddy.realGetDistance({Id=enemyId,DestinationId=first})
    local d2=Buddy.realGetDistance({Id=enemyId,DestinationId=second})
    local id=first
    if type(d1)=="number" and type(d2)=="number" then
        if d2<d1*0.85 then id=second
        elseif d1<d2*0.85 then id=first
        elseif rec and (rec.id==first or rec.id==second) then id=rec.id
        else id=d2<d1 and second or first end
    end
    Buddy.enemyPicks[enemyId]={id=id,at=now}
    return id
end

function Buddy.InstallPlayerTargetSelection()
    if Buddy.playerTargetHooked or type(GetTargetId)~="function" then return end
    Buddy.playerTargetHooked=true
    local original=GetTargetId
    GetTargetId=function(enemy,aiData)
        local data=aiData or enemy
        local room=CurrentRun and CurrentRun.CurrentRoom
        if Role()~="host" or not enemy or not ActiveEnemies or ActiveEnemies[enemy.ObjectId]~=enemy
            or not data or not room or data.TargetSelf or data.TargetId or data.TargetComboPartner
            or data.CreateOwnTarget or data.TargetFriends or IsCharmed({Id=enemy.ObjectId})
            or data.TargetSpawnPoints or data.TargetName or room.TauntTargetId then
            return original(enemy,aiData)
        end
        local target=Buddy.EnemyTarget(enemy.ObjectId)
        if not target then return nil end
        local first,hidden=Buddy.PlayerAim(MyHero(),false)
        local second,peerHidden=Buddy.PlayerAim(rawget(CurrentRun,"Hero2"),true)
        if data.CancelIfInvisTarget and ((hidden and target==first) or (peerHidden and target==second)) then return nil end
        -- Preserve the game's offset/random target creation and anchor writes;
        -- change only the default player target supplied to that code.
        if data.AnchorTargetIdOnPlayer and data.AnchorTargetId==nil then
            data.AnchorTargetId=SpawnObstacle({Name="BlankObstacle",DestinationId=target,Group="Scripting"})
        end
        local copy={} for k,v in pairs(data) do copy[k]=v end
        copy.TargetId=target
        local result=original(enemy,copy)
        if copy.AnchorTargetId~=nil then data.AnchorTargetId=copy.AnchorTargetId end
        return result
    end
end

-- Подмена запроса «где герой» в вызове врага. Врагом считается тот, кто есть в
-- `ActiveEnemies`; вызовы героя и интерфейса не затрагиваются.
function Buddy.SwapTarget(args)
    if type(args) ~= "table" or args.DestinationId == nil or args.Id == nil or ActiveEnemies == nil
        or Role() ~= "host" then
        return args
    end
    local hero = MyHero()
    if hero == nil or args.DestinationId ~= hero.ObjectId or ActiveEnemies[args.Id] == nil then
        return args
    end
    local to = Buddy.EnemyTarget(args.Id)
    if to == nil or to == hero.ObjectId then
        return args
    end
    local copy = {}
    for k, v in pairs(args) do
        copy[k] = v
    end
    copy.DestinationId = to
    return copy
end

-- Capture the destination passed to the game after cooperative retargeting.
-- AI can fire at its own temporary point or a stealth decoy, not a hero body.
function Buddy.EnemyAimContext()
    local context=CurrentRun and CurrentRun.CurrentRoom
    if Buddy.enemyAimContext~=context then
        Buddy.enemyAimContext=context
        if NetResetEnemyFireAim then NetResetEnemyFireAim() end
    end
end

function Buddy.CaptureEnemyFire(args)
    if Role()~="host" or type(args)~="table" or not CurrentRun or not CurrentRun.CurrentRoom then return end
    local id=args.Id
    local unit=id and ((ActiveEnemies and ActiveEnemies[id]) or enemyByKey[enemyKey[id]])
    if not unit or not args.Weapon or not args.DestinationId then return end
    local point=GetLocation({Id=args.DestinationId})
    if not point or type(point.X)~="number" or type(point.Y)~="number" then return end
    if Buddy.enemyFireRoom~=CurrentRun.CurrentRoom then
        Buddy.enemyFireRoom=CurrentRun.CurrentRoom Buddy.enemyFireTargets={}
    end
    local weapons=Buddy.enemyFireTargets[id] or {}
    Buddy.enemyFireTargets[id]=weapons
    weapons[args.Weapon]={owner=unit,context=CurrentRun.CurrentRoom,at=_worldTime or 0,x=point.X,y=point.Y}
end

function Buddy.EnemyFireAim(owner,weapon,volley)
    if Role()=="host" and owner and NetTakeEnemyFireAim and type(volley)=="number" and volley>=0 then
        local x,y=NetTakeEnemyFireAim(owner.ObjectId,weapon,volley)
        if type(x)=="number" and type(y)=="number" then return {X=x,Y=y},"native" end
    end
    local weapons=owner and Buddy.enemyFireTargets and Buddy.enemyFireTargets[owner.ObjectId]
    local captured=weapons and weapons[weapon]
    local age=captured and ((_worldTime or 0)-captured.at)
    if captured and captured.owner==owner and captured.context==(CurrentRun and CurrentRun.CurrentRoom)
        and age>=0 and age<=0.5 then return {X=captured.x,Y=captured.y},"request" end
end

function Buddy.InstallEnemyTargeting()
    Buddy.InstallPlayerTargetSelection()
    if Buddy.targetHooked or GetDistance == nil then
        return
    end
    Buddy.targetHooked = true
    Buddy.realGetDistance = GetDistance

    for _, name in ipairs({ "Move", "NotifyWithinDistance", "NotifyOutsideDistance", "AngleTowardTarget",
        "GetDistance", "FireWeaponFromUnit" }) do
        local real = _G[name]
        if type(real) == "function" then
            local nativeFire=name=="FireWeaponFromUnit"
            _ENV[name] = function(args, ...)
                local actual=Buddy.SwapTarget(args)
                if nativeFire then Buddy.CaptureEnemyFire(actual) end
                return real(actual, ...)
            end
        end
    end

end
roomSync.ActivityScope=function()
    local i=instance()
    return tostring(CurrentRoomName()).."/"..tostring(i and i.seq or 0).."/"..tostring(i and i.sid or 0)
 end
 roomSync.RunIdentity=function()
    local i=instance()
    return i and ("run-"..i.sid)
 end
 -- Embedded stones follow the owner's actual vanilla inventory. A replayed
-- projectile can expire through PL before local collision, so it cannot own it.
function Buddy.AmmoStateScope()
    local run=CurrentRun local room=run and run.CurrentRoom
    if not room or CurrentDeathAreaRoom~=nil or CurrentRoomName()~=room.Name then return nil end
    local identity=roomSync.RunIdentity(run)
    if not identity then return nil end
    return tostring(identity).."/"..roomSync.ActivityScope()
end

function Buddy.AmmoStateToken(value)
    return type(value)=="string" and #value>0 and #value<=256 and string.match(value,"^[%w_/%-%.]+$")~=nil
end

function Buddy.BuildAmmoState()
    local hero=MyHero() local room=CurrentRun and CurrentRun.CurrentRoom
    if not hero or not room then return nil end
    local book=Buddy.ammoSourceBook
    if not book or book.hero~=hero or book.id~=hero.ObjectId or book.room~=room then
        book={hero=hero,id=hero.ObjectId,room=room,keys=setmetatable({},{__mode="k"})}
        Buddy.ammoSourceBook=book
    end
    local records={} local seen={}
    for key,enemy in pairs(enemyByKey or {}) do
        if enemy and not enemy.IsDead and IsPlaced(enemy.ObjectId) then
            for _,ammo in pairs(enemy.StoredAmmo or {}) do
                if ammo.AttackerId==hero.ObjectId and type(ammo.Count)=="number" and ammo.Count>0 then
                    local count=ammo.Count local weapon=ammo.WeaponName or "RangedWeapon"
                    if count%1~=0 or count>128 or not Buddy.AmmoStateToken(key) or not Buddy.AmmoStateToken(weapon) then return nil end
                    local serial=book.keys[ammo]
                    if not serial then Buddy.ammoKeySerial=(Buddy.ammoKeySerial or 0)+1 serial=Buddy.ammoKeySerial book.keys[ammo]=serial end
                    if seen[serial] then return nil end seen[serial]=true
                    records[#records+1]={serial=serial,text=serial..":"..key..":"..weapon..":"..count}
                    if #records>128 then return nil end
                end
            end
        end
    end
    table.sort(records,function(a,b)return a.serial<b.serial end)
    local text={} for _,record in ipairs(records) do text[#text+1]=record.text end
    return #text==0 and "-" or table.concat(text,";")
end

function Buddy.DecodeAmmoState(payload)
    if payload=="-" then return {} end
    if type(payload)~="string" or #payload>65536 or payload=="" then return nil end
    local records={} local count=0
    for record in string.gmatch(payload,"[^;]+") do
        local id,target,weapon,amount=string.match(record,"^(%d+):([^:]+):([^:]+):(%d+)$")
        id,amount=tonumber(id),tonumber(amount)
        if not id or id<1 or id>9007199254740991 or not amount or amount<1 or amount>128
            or not Buddy.AmmoStateToken(target) or not Buddy.AmmoStateToken(weapon) or records[id] then return nil end
        records[id]={id=id,target=target,weapon=weapon,count=amount}
        count=count+1 if count>128 then return nil end
    end
    if count==0 or payload:sub(1,1)==";" or payload:sub(-1)==";" or payload:find(";;",1,true) then return nil end
    return records
end

function Buddy.OnAmmoState(text)
    local scope,revision,payload=string.match(text,"^BA (%S+) (%d+) (%S+)$")
    if not scope then return false end
    if scope~=Buddy.AmmoStateScope() then return true end
    revision=tonumber(revision)
    if not revision or revision>9007199254740991 then return true end
    local previous=Buddy.ammoIncomingRevision or -1
    if revision<previous then return true end
    if revision==previous then
        local desired=Buddy.ammoDesired
        if desired and desired.scope==scope and desired.payload==payload then desired.room=CurrentRun.CurrentRoom end
        return true
    end
    local decoded=Buddy.DecodeAmmoState(payload)
    if not decoded then return true end
    Buddy.ammoIncomingRevision=revision
    Buddy.ammoDesired={scope=scope,room=CurrentRun.CurrentRoom,records=decoded,payload=payload}
    return true
end

function Buddy.AmmoRecordInCurrentMap(record)
    return CurrentRun and record.room==CurrentRun.CurrentRoom and record.map==CurrentRoomName()
        and record.enemy and IsPlaced(record.enemy.ObjectId)
end

function Buddy.RemoveForeignAmmo(record)
    local enemy,ammo=record.enemy,record.ammo
    if not enemy or not ammo then return end
    local current=Buddy.AmmoRecordInCurrentMap(record)
    local anchors=current and EnemyHealthDisplayAnchors and EnemyHealthDisplayAnchors[enemy.ObjectId.."storedAmmo"]
    if anchors then
        for i=#anchors,1,-1 do
            if anchors[i].Data==ammo then pcall(Destroy,{Id=anchors[i].Id}) table.remove(anchors,i) end
        end
    end
    for i=#(enemy.StoredAmmo or {}),1,-1 do if enemy.StoredAmmo[i]==ammo then table.remove(enemy.StoredAmmo,i) end end
    if current and #(enemy.StoredAmmo or {})==0 then
        pcall(ClearEffect,{Id=enemy.ObjectId,Name="StoredAmmoSlowReduceDamageOutput",CoopNetEcho=true})
        pcall(ClearEffect,{Id=enemy.ObjectId,Name="StoredAmmoSlow",CoopNetEcho=true})
    end
end

function Buddy.EnsureForeignAmmoIcon(record,peer)
    if not Buddy.AmmoRecordInCurrentMap(record) then return end
    local enemy,ammo=record.enemy,record.ammo
    local anchors=EnemyHealthDisplayAnchors local anchor=anchors and anchors[enemy.ObjectId]
    if not anchor then return end
    local key=enemy.ObjectId.."storedAmmo"
    for _,item in pairs(anchors[key] or {}) do if item.Data==ammo then return end end
    if enemy.UseBossHealthBar then
        local id=CreateScreenObstacle({Name="BlankObstacle",Group="Combat_Menu",DestinationId=anchor})
        SetThingProperty({Property="SortMode",Value="Id",DestinationId=id})
        anchors[key]=anchors[key] or {}
        table.insert(anchors[key],{Data=ammo,Id=id})
        SetAnimation({Name="AmmoEmbeddedInEnemyIcon",DestinationId=id})
        for i,item in ipairs(anchors[key]) do Attach({Id=item.Id,DestinationId=anchor,OffsetX=330*(enemy.BarXScale or 1)-i*22,OffsetY=-30}) end
    else
        AddStoredAmmoIcon(enemy,ammo,GetWeaponData(peer,ammo.WeaponName))
    end
end

function Buddy.ResetAmmoState()
    for _,record in pairs(Buddy.ammoTracked or {}) do Buddy.RemoveForeignAmmo(record) end
    Buddy.ammoTracked={}
    Buddy.ammoDesired=nil Buddy.ammoIncomingRevision=nil Buddy.ammoSentAt=nil
end

function Buddy.ApplyAmmoState()
    local tracked=Buddy.ammoTracked or {} Buddy.ammoTracked=tracked
    local wanted=Buddy.ammoDesired local scope=Buddy.AmmoStateScope()
    if not wanted or wanted.scope~=scope or not CurrentRun or wanted.room~=CurrentRun.CurrentRoom then
        for id,record in pairs(tracked) do
            if not Buddy.AmmoRecordInCurrentMap(record) then Buddy.RemoveForeignAmmo(record) tracked[id]=nil end
        end
        return
    end
    local peer=rawget(CurrentRun,"Hero2")
    if not peer or Buddy.Id==nil or peer.ObjectId~=Buddy.Id or not IsPlaced(peer.ObjectId) then return end
    for id,record in pairs(tracked) do
        local desired=wanted.records[id]
        if not desired or record.actor~=Buddy.Id or record.room~=CurrentRun.CurrentRoom
            or record.enemy~=enemyByKey[desired.target] or record.ammo.WeaponName~=desired.weapon then
            Buddy.RemoveForeignAmmo(record) tracked[id]=nil
        end
    end
    -- Reconcile entries left by an earlier native replay or a loaded room.
    -- Only foreign ownership is eligible; preserve every personal table/ref.
    local retained={} for _,record in pairs(tracked) do retained[record.ammo]=true end
    for _,enemy in pairs(enemyByKey or {}) do
        for i=#(enemy.StoredAmmo or {}),1,-1 do
            local ammo=enemy.StoredAmmo[i]
            if ammo.AttackerId==Buddy.Id and not retained[ammo] then
                Buddy.RemoveForeignAmmo({enemy=enemy,ammo=ammo,room=CurrentRun.CurrentRoom,map=CurrentRoomName()})
            end
        end
    end
    for id,desired in pairs(wanted.records) do
        local enemy=enemyByKey[desired.target]
        if enemy and not enemy.IsDead and IsPlaced(enemy.ObjectId) then
            local record=tracked[id]
            if not record then
                local ammo={Id=-id,Count=desired.count,AttackerId=Buddy.Id,WeaponName=desired.weapon,CoopNetAmmoState=true}
                enemy.StoredAmmo=enemy.StoredAmmo or {} table.insert(enemy.StoredAmmo,ammo)
                record={enemy=enemy,ammo=ammo,room=CurrentRun.CurrentRoom,map=CurrentRoomName(),actor=Buddy.Id}
                tracked[id]=record
            else record.ammo.Count=desired.count end
            Buddy.EnsureForeignAmmoIcon(record,peer)
        elseif tracked[id] then Buddy.RemoveForeignAmmo(tracked[id]) tracked[id]=nil end
    end
end

function Buddy.InstallAmmoState()
    if Buddy.ammoInstalled or type(GetWeaponData)~="function" then return end
    Buddy.ammoInstalled=true
    local real=GetWeaponData
    GetWeaponData=function(unit,name)
        local data=real(unit,name)
        if unit and Buddy.Id~=nil and unit.ObjectId==Buddy.Id and data and type(data.StoreAmmoOnHit)=="number" and data.StoreAmmoOnHit>0 then
            local copy=ShallowCopyTable(data) copy.StoreAmmoOnHit=0 return copy
        end
        return data
    end
end

function Buddy.PumpAmmoState()
    local now=_worldTime or 0
    local scope=Buddy.AmmoStateScope()
    if scope and (Buddy.ammoScanAt==nil or now<Buddy.ammoScanAt or now-Buddy.ammoScanAt>=.05) then
        Buddy.ammoScanAt=now
        local payload=Buddy.BuildAmmoState()
        local contextChanged=Buddy.ammoSentBook~=Buddy.ammoSourceBook
        if payload and (contextChanged or payload~=Buddy.ammoSentPayload or scope~=Buddy.ammoSentScope or Buddy.ammoSentAt==nil or now<Buddy.ammoSentAt or now-Buddy.ammoSentAt>=.25) then
            if contextChanged or payload~=Buddy.ammoSentPayload or scope~=Buddy.ammoSentScope then Buddy.ammoWireSerial=(Buddy.ammoWireSerial or 0)+1 end
            Buddy.ammoSentPayload,Buddy.ammoSentScope,Buddy.ammoSentAt=payload,scope,now
            Buddy.ammoSentBook=Buddy.ammoSourceBook
            NetSend("BA "..scope.." "..Buddy.ammoWireSerial.." "..payload)
        end
    end
    Buddy.ApplyAmmoState()
end

-- Actual private AmmoPack snapshots; the peer objects remain non-interactive.
function loot.CanSendGroundState()
    if type(NetGroundAmmoOpacityReady)~="function" or type(NetGroundAmmoState)~="function" then return false end
    local ok,ready=pcall(NetGroundAmmoOpacityReady)
    local hero=MyHero()
    return ok and ready==true and hero and IsPlaced(hero.ObjectId) and Buddy.AmmoStateScope()~=nil
end

function loot.GroundInteger(value,maximum)
    return type(value)=="number" and value==value and value%1==0 and value>=0 and value<=maximum
end

function loot.GroundCoordinate(value,maximum)
    if type(value)~="number" or value~=value or math.abs(value)>maximum then return nil end
    return math.floor(value*100+.5)
end

function loot.GroundOpacity(value)
    if type(value)~="number" or value~=value or value<0 or value>1 then return nil end
    return math.floor(value*1000000+.5)
end

function loot.BuildGroundState()
    if not loot.CanSendGroundState() then return nil end
    local hero=MyHero() local room=CurrentRun.CurrentRoom local run=CurrentRun
    local book=loot.groundSourceBook
    if not book or book.hero~=hero or book.id~=hero.ObjectId or book.room~=room or book.run~=run then
        book={hero=hero,id=hero.ObjectId,room=room,run=run,entries={}}
        loot.groundSourceBook=book
    end
    local ids=GetIdsByType({Name="AmmoPack"})
    if type(ids)~="table" then return nil end
    local records,entries,seen={},{},{} local fxSerial=loot.groundFxSerial or 0
    for _,id in pairs(ids) do
        local key=loot.keys and loot.keys[id]
        -- An unregistered item may still be in its creation callback. Never
        -- turn an incomplete source read into an authoritative empty state.
        if not key or not loot.personal or not loot.personal[key] then return nil end
        if not Buddy.AmmoStateToken(key) or seen[key] then return nil end seen[key]=true
        local ok,x,y,z,target,fx,opacity=pcall(NetGroundAmmoState,hero.ObjectId,id)
        if not ok or type(target)~="number" or target%1~=0 or type(fx)~="string" then return nil end
        x,y,z=loot.GroundCoordinate(x,10000000),loot.GroundCoordinate(y,10000000),loot.GroundCoordinate(z,10000)
        opacity=loot.GroundOpacity(opacity)
        if x==nil or y==nil or z==nil or opacity==nil then return nil end
        local previous=book.entries[key]
        local entry={id=id,target=target,fx="-",event=0}
        if previous and previous.id==id and previous.target==target then
            entry.fx,entry.event=previous.fx,previous.event
        elseif target==hero.ObjectId and fx=="HermesWings_Ammo" then
            if fxSerial>=9007199254740991 then return nil end
            fxSerial=fxSerial+1 entry.fx,entry.event="h",fxSerial
        end
        entries[key]=entry
        records[#records+1]={key=key,text=key..":"..string.format("%d:%d:%d",x,y,z)..":"..entry.fx..":"..string.format("%.0f",entry.event)..":"..string.format("%d",opacity)}
        if #records>128 then return nil end
    end
    table.sort(records,function(a,b)return a.key<b.key end)
    local result={} for _,record in ipairs(records) do result[#result+1]=record.text end
    book.entries=entries loot.groundFxSerial=fxSerial
    return #result==0 and "-" or table.concat(result,";")
end

function loot.DecodeGroundState(payload)
    if payload=="-" then return {} end
    if type(payload)~="string" or payload=="" or #payload>65536 or payload:sub(1,1)==";" or payload:sub(-1)==";" or payload:find(";;",1,true) then return nil end
    local result={} local count=0
    for record in string.gmatch(payload,"[^;]+") do
        local key,x,y,z,fx,event,opacity=string.match(record,"^([^:]+):(-?%d+):(-?%d+):(-?%d+):([h%-]):(%d+):(%d+)$")
        x,y,z,event,opacity=tonumber(x),tonumber(y),tonumber(z),tonumber(event),tonumber(opacity)
        if not Buddy.AmmoStateToken(key) or result[key] or not x or not y or not z
            or math.abs(x)>1000000000 or math.abs(y)>1000000000 or math.abs(z)>1000000
            or not loot.GroundInteger(opacity,1000000) or not loot.GroundInteger(event,9007199254740991) or (fx=="h" and event<1) or (fx=="-" and event~=0) then return nil end
        result[key]={x=x/100,y=y/100,z=z/100,fx=fx,event=event,opacity=opacity/1000000}
        count=count+1 if count>128 then return nil end
    end
    return count>0 and result or nil
end

function loot.OnGroundState(text)
    if text:sub(1,3)~="GS " then return false end
    local scope,revision,payload=string.match(text,"^GS (%S+) (%d+) (%S+)$")
    if not scope or not Buddy.AmmoStateToken(scope) or scope~=Buddy.AmmoStateScope() then return true end
    revision=tonumber(revision)
    if not loot.GroundInteger(revision,9007199254740991) then return true end
    local prior=loot.groundIncomingRevision or -1
    if revision<prior then return true end
    if revision==prior then
        local wanted=loot.groundDesired
        if wanted and wanted.scope==scope and wanted.payload==payload then wanted.room=CurrentRun.CurrentRoom end
        return true
    end
    local decoded=loot.DecodeGroundState(payload)
    if not decoded then return true end
    loot.groundIncomingRevision=revision
    loot.groundDesired={scope=scope,room=CurrentRun.CurrentRoom,records=decoded,payload=payload}
    return true
end

function loot.GroundStateIsAuthoritative()
    local wanted=loot.groundDesired
    return wanted and CurrentRun and wanted.room==CurrentRun.CurrentRoom and wanted.scope==Buddy.AmmoStateScope()
end

function loot.GroundRecordInCurrentMap(record)
    return CurrentRun and record.room==CurrentRun.CurrentRoom and record.map==CurrentRoomName()
end

function loot.RemoveGroundVisual(key,record)
    if loot.GroundRecordInCurrentMap(record) and IsAlive({Id=record.id}) then pcall(Destroy,{Id=record.id}) end
    if loot.stonesRoom==record.room and loot.stones and loot.stones[key]==record.id then loot.stones[key]=nil end
end

function loot.ResetGroundState()
    for key,record in pairs(loot.groundTracked or {}) do loot.RemoveGroundVisual(key,record) end
    if CurrentRun and loot.stonesRoom==CurrentRun.CurrentRoom then
        for key,id in pairs(loot.stones or {}) do
            if IsAlive({Id=id}) then pcall(Destroy,{Id=id}) end loot.stones[key]=nil
        end
    end
    loot.groundTracked={} loot.groundDesired=nil loot.groundIncomingRevision=nil
    loot.groundSentAt=nil loot.groundScanAt=nil loot.stoneQueue={}
end

function loot.ApplyGroundState()
    local tracked=loot.groundTracked or {} loot.groundTracked=tracked
    local wanted=loot.groundDesired local scope=Buddy.AmmoStateScope()
    for key,record in pairs(tracked) do
        if not loot.GroundRecordInCurrentMap(record) or record.scope~=scope then
            loot.RemoveGroundVisual(key,record) tracked[key]=nil
        end
    end
    if not loot.GroundStateIsAuthoritative() then return end
    local room=CurrentRun.CurrentRoom
    if loot.stonesRoom~=room then loot.stonesRoom=room loot.stones={} end
    loot.stones=loot.stones or {}
    -- Reconcile legacy visuals too. This table contains only foreign visual
    -- obstacles; source consumables and personal native actors are elsewhere.
    for key,id in pairs(loot.stones) do
        if not wanted.records[key] then
            loot.RemoveGroundVisual(key,{id=id,room=room,map=CurrentRoomName()}) tracked[key]=nil
        end
    end
    for key,record in pairs(tracked) do
        if not wanted.records[key] then loot.RemoveGroundVisual(key,record) tracked[key]=nil end
    end
    for key,desired in pairs(wanted.records) do
        local record=tracked[key]
        if record and (loot.stones[key]~=record.id or not IsAlive({Id=record.id})) then
            loot.RemoveGroundVisual(key,record) tracked[key]=nil record=nil
        end
        if not record then
            local id=loot.stones[key]
            if not id or not IsAlive({Id=id}) then
                local ok,value=pcall(SpawnObstacle,{Name="BlankObstacle",Group="Standing",LocationX=desired.x,LocationY=desired.y})
                if ok and loot.GroundInteger(value,2147483647) and value>0 then id=value else id=nil end
            end
            if id then
                -- GetZLocation includes AmmoPack's real current height. The
                -- legacy fixed animation OffsetZ60 must not be added again.
                local ok=pcall(SetAnimation,{Name="AmmoPack",DestinationId=id,OffsetZ=0,CoopNetEcho=true})
                if ok then
                    record={id=id,room=room,map=CurrentRoomName(),scope=scope,played=0}
                    loot.stones[key]=id tracked[key]=record
                else pcall(Destroy,{Id=id}) end
            end
        end
        if record then
            if record.opacity~=desired.opacity then
                local ok,result=pcall(SetAlpha,{Id=record.id,Fraction=desired.opacity,Duration=0,CoopNetEcho=true})
                if ok and result~=false then record.opacity=desired.opacity end
            end
            local point=GetLocation({Id=record.id})
            if point then
                local dx,dy=desired.x-point.X,desired.y-point.Y
                if math.abs(dx)+math.abs(dy)>.0001 then Teleport({Id=record.id,DestinationId=record.id,OffsetX=dx,OffsetY=dy,CoopNetEcho=true}) end
            end
            local z=GetZLocation({Id=record.id})
            if type(z)=="number" and math.abs(desired.z-z)>.0001 then AdjustZLocation({Id=record.id,Distance=desired.z-z,Duration=0,CoopNetEcho=true}) end
            if desired.fx=="h" and desired.event>record.played and Buddy.LoadBoonAssets("R|"..Buddy.BoonValue("HermesWings_Ammo")) then
                local ok,result=pcall(CreateAnimation,{Name="HermesWings_Ammo",DestinationId=record.id,CoopNetEcho=true})
                if ok and result~=false then record.played=desired.event end
            end
        end
    end
end

function loot.PumpGroundState()
    local now=_worldTime or 0 local scope=Buddy.AmmoStateScope()
    local book=loot.groundSourceBook local interval=book and next(book.entries) and 1/60 or .05
    if scope and (loot.groundScanAt==nil or now<loot.groundScanAt or now-loot.groundScanAt>=interval) then
        loot.groundScanAt=now
        local payload=loot.BuildGroundState()
        local changed=loot.groundSentBook~=loot.groundSourceBook
        if payload and (changed or payload~=loot.groundSentPayload or scope~=loot.groundSentScope
            or loot.groundSentAt==nil or now<loot.groundSentAt or now-loot.groundSentAt>=.25) then
            if changed or payload~=loot.groundSentPayload or scope~=loot.groundSentScope then
                if (loot.groundWireSerial or 0)>=9007199254740991 then return end
                loot.groundWireSerial=(loot.groundWireSerial or 0)+1
            end
            loot.groundSentPayload,loot.groundSentScope,loot.groundSentAt=payload,scope,now
            loot.groundSentBook=loot.groundSourceBook
            NetSend("GS "..scope.." "..string.format("%.0f",loot.groundWireSerial or 0).." "..payload)
        end
    end
    loot.ApplyGroundState()
end

function loot.GroundChangedResult(...)
    loot.groundScanAt=nil
    return ...
end

local realDamage = nil
local realKill = nil
local damageStats = { sent = 0, taken = 0 }
local damageSeen = {}
local damageStamp = 0

do
local function context()
 local run=CurrentRun local room=run and run.CurrentRoom local role=Role()
 if not run or not room then return false end
 if enemyKeyStats.healthRun~=run or enemyKeyStats.healthRoom~=room or enemyKeyStats.healthRole~=role
  or enemyKeyStats.healthPeer~=roomSync.peerVM then
  enemyKeyStats.healthRun,enemyKeyStats.healthRoom,enemyKeyStats.healthRole=run,room,role
  enemyKeyStats.healthPeer=roomSync.peerVM
  enemyKeyStats.hostHealthState,enemyKeyStats.seenHostHealth={},{}
 end
 return true
end
local function valid(value)
 return type(value)=="number"and value==value and value>=0 and value<math.huge
end
function enemyKeyStats.HostHealthState(enemy,key)
 if Role()~="host"or not context()or type(enemy)~="table"or type(key)~="string"
  or enemyByKey[key]~=enemy or enemyKey[enemy.ObjectId]~=key or not valid(enemy.Health)then return end
 local health=math.floor(enemy.Health*100+.5)
 local state=enemyKeyStats.hostHealthState[key]
 if not state then state={revision=0,health=health}enemyKeyStats.hostHealthState[key]=state
 elseif state.health~=health then state.revision=state.revision+1 state.health=health end
 return state.revision,health
end
function enemyKeyStats.RepublishHealth(enemy,key)
 local revision=enemyKeyStats.HostHealthState(enemy,key)
 if revision~=nil then
  enemyKeyStats.hostHealthState[key].revision=revision+1
 end
end
function enemyKeyStats.ApplyHostHealth(enemy,key,health,revision)
 if Role()~="client"or not context()or type(enemy)~="table"or enemyByKey[key]~=enemy
  or not valid(health)or not valid(revision)or revision~=math.floor(revision)then return false end
 local state=enemyKeyStats.seenHostHealth[key]
 if state and revision<=state.revision then return false end
 enemyKeyStats.seenHostHealth[key]={revision=revision,health=health}
 -- The host's K owns the actual death. Keep the replica available for that
 -- native path; the authoritative source and both players remain untouched.
 enemy.Health=math.max(1,health)
 return true
end
function enemyKeyStats.ReceivedHealthDelta(victim,hit)
 if Role()~="client"or hit.healthRevision==nil then return hit.delta end
 enemyKeyStats.ApplyHostHealth(victim,hit.key,hit.authoritativeHealth,hit.healthRevision)
 -- X4 and N2 describe the same canonical health revision. DamageEnemy still
 -- presents the hit and consumes its once-only armor/shield deltas, while
 -- health comes from the authoritative absolute value exactly once.
 return{health=0,armor=hit.delta and hit.delta.armor or 0,shields=hit.delta and hit.delta.shields or 0}
end
end

do
-- A received hit's local proxy is not evidence that its original source was
-- the player: hosts also publish NPC and environment damage. Carry the actual
-- source kind/name with the damage, then preserve the stock special hit texts.
-- Stock touchdown weapons use the local hero as their native emitter.
-- That proxy does not give the client authority over room rubble damage.
-- Each world keeps its native fragments/FX; keyed NPC health belongs to host.
function Buddy.RoomOwnsRubbleDamage(args)
 local weapon=args and args.SourceWeapon
 if not weapon or not WeaponSets then return false end
 for _,name in ipairs(WeaponSets.RubbleWeapons or {})do
  if weapon==name then return true end
 end
 return false
end
function Buddy.SourceDamageActor(args)
 local attacker=args and args.AttackerTable
 local id=args and(args.AttackerId or(attacker and attacker.ObjectId))
 local mine=MyHero()local peer=CurrentRun and rawget(CurrentRun,"Hero2")
 local kind="W"
 if id and((mine and id==mine.ObjectId)or(peer and id==peer.ObjectId))then kind="P"
 elseif attacker and EnemyData and EnemyData[attacker.Name]then kind="N"end
 local name=args and args.AttackerName or(attacker and attacker.Name)
 if type(name)~="string"or name==""or name:find("%s")then name="-"end
 return kind,name
end
function Buddy.PlayWallHitPresentation(victim,args,...)
 if args and args.CoopNetEcho and args.CoopNetSourcePlayer then
  local attacker=args.AttackerTable
  local obstacle=args.AttackerName and ObstacleData and ObstacleData[args.AttackerName]
  local weapon=args.SourceWeapon and WeaponData and WeaponData[args.SourceWeapon]
  if not(attacker and attacker.HitText)and not(obstacle and obstacle.HitText)and not(weapon and weapon.HitText)then
   -- Stock fallback assumes every non-local, non-NPC attacker is a wall.
   -- Explicit source-player provenance excludes that fallback, without
   -- replacing the attacker or changing the current hero/coroutine context.
   return
  end
 end
 return Buddy.nativeWallHitPresentation(victim,args,...)
end
function Buddy.InstallWallHitPresentation()
 if Buddy.nativeWallHitPresentation or not WallHitPresentation then return end
 Buddy.nativeWallHitPresentation=WallHitPresentation
 WallHitPresentation=Buddy.PlayWallHitPresentation
end
end

local function InstallDamageRelay()
    if realDamage ~= nil or Damage == nil or Kill == nil then
        return
    end

    Buddy.InstallWallHitPresentation()
    realDamage = Damage
    realKill = Kill

    Damage = function(victim, triggerArgs)
        if victim and victim.CoopNetEmitter then return end
        local bomb = Buddy.GunBombRecord(victim)
        local bombs = bomb and Buddy.GunBombContext()
        if bombs and bomb.context == bombs and victim.Name == "GunBombUnit" then
            if bomb.owner ~= bombs.mine then
                local attacker = triggerArgs and (triggerArgs.AttackerId or (triggerArgs.AttackerTable and triggerArgs.AttackerTable.ObjectId))
                if triggerArgs and not triggerArgs.CoopNetEcho
                    and (attacker == bombs.mine.ObjectId or (Role() == "host" and attacker ~= Buddy.Id)) then
                    -- Keep the stock invulnerability, immunity and additive
                    -- damage gates. DamageEnemy receives the multiplied result.
                    return realDamage(victim, triggerArgs)
                end
                return
            end
            -- A partner's native projectile may ignite our authoritative orb.
            -- Its damage remains forbidden against ordinary mirrored enemies.
            return realDamage(victim, triggerArgs)
        end
        local bossKey = victim and victim.ObjectId and enemyKey[victim.ObjectId]
        if bossKey and Role() == "client" then roomSync.ApplyBossAuthority(victim, bossKey) end
        -- Тело напарника здесь не бьётся: за его здоровье отвечает его копия.
        --
        -- Своими руками мы этого и не делали, но теперь на каждой копии летают
        -- зеркальные снаряды врагов, и они попадают в оба тела. Урон, посчитанный
        -- дважды на двух машинах, дал бы напарнику двойной расход здоровья, а
        -- вслед за ним - лишние падения. Показание всё равно приезжает пакетом
        -- от хозяина тела, поэтому здесь просто выходим.
        if victim ~= nil and CurrentRun ~= nil and triggerArgs ~= nil
            and triggerArgs.EffectName ~= "CoopNet" and triggerArgs.CoopNetEcho ~= true then
            local partner = rawget(CurrentRun, "Hero2")
            local mine = MyHero()

            if partner ~= nil and victim == partner and mine ~= nil and victim ~= mine then
                return
            end

            -- Зеркало напарника само урона не наносит. Всё, чем оно бьёт здесь, -
            -- повтор для глаз (взмах `Buddy.Attack`, дар `Buddy.OnPower`), а
            -- настоящий урон напарника посчитала его копия и прислала числом
            -- (`X`, помечен `CoopNetEcho`). Засчитать повтор - ударить дважды.
            local attacker = triggerArgs.AttackerTable
            if partner ~= nil and (attacker == partner
                or (triggerArgs.AttackerId ~= nil and triggerArgs.AttackerId == partner.ObjectId)) then
                return
            end
        end

        -- Смертельный удар по своему герою здесь НЕ решается - см.
        -- `roomSync.InstallLastStand`: до множителей (`Combat.lua:750-753`)
        -- смертельность не видна.


        return realDamage(victim, triggerArgs)
    end

    -- DamageEnemy receives the native, already multiplied result. Relay after
    -- it applies armor/health, but before Damage can enter a yielding Kill.
    -- Armor and hit shields have already consumed the owner's critical
    -- bonuses. Apply the recorded deltas without evaluating local traits.
    if ProcessHealthBuffer then
        Buddy.nativeHealthBuffer = ProcessHealthBuffer
        ProcessHealthBuffer = function(victim, args)
            local delta = args.CoopNetDamage
            if args.CoopNetEcho and delta then
                victim.Health = math.max(0, victim.Health-delta.health)
                if victim.HealthBuffer then
                    local before = victim.HealthBuffer
                    victim.HealthBuffer = math.max(0, before-delta.armor)
                    if before > 0 and victim.HealthBuffer == 0 then
                        DoEnemyHealthBufferDeplete(victim)
                        thread(ArmorBreakPresentation, victim)
                    end
                end
                if victim.HitShields then victim.HitShields = math.max(0, victim.HitShields-delta.shields) end
                return true
            end
            return Buddy.nativeHealthBuffer(victim, args)
        end
    end
    if DisplayDamageText then
        Buddy.nativeDamageText = DisplayDamageText
        DisplayDamageText = function(victim, args)
            if args and args.CoopNetEcho then
                local display = {}
                for k,v in pairs(args) do display[k]=v end
                local hero = MyHero()
                display.AttackerId = hero and hero.ObjectId or args.AttackerId
                return Buddy.nativeDamageText(victim, display)
            end
            return Buddy.nativeDamageText(victim, args)
        end
    end
    Buddy.nativeDamageEnemy = DamageEnemy
    DamageEnemy = function(victim, args)
        if victim and victim.CoopNetEmitter then return end
        local bomb = Buddy.GunBombRecord(victim)
        local bombs = bomb and Buddy.GunBombContext()
        if bombs and bomb.context == bombs and victim.Name == "GunBombUnit" and bomb.owner ~= bombs.mine then
            local amount = args and tonumber(args.DamageAmount) or 0
            local effect = args and args.EffectName and EffectData and EffectData[args.EffectName]
            if effect and effect.NonPlayerDamageMultiplier then amount = amount * effect.NonPlayerDamageMultiplier end
            if args and args.AttackerIsObstacle and bombs.room.WallSlamMultiplier then amount = amount * bombs.room.WallSlamMultiplier end
            local attacker = args and (args.AttackerId or (args.AttackerTable and args.AttackerTable.ObjectId))
            if args and not args.CoopNetEcho and amount ~= 0
                and (attacker == bombs.mine.ObjectId or (Role() == "host" and attacker ~= Buddy.Id)) then Buddy.RequestGunBombFuse(bomb) end
            return
        end
        if victim and type(victim.Health)=="number" and type(victim.MaxHealth)~="number" then
            if not victim.CoopNetInvalidHealthReported then
                victim.CoopNetInvalidHealthReported=true
                CoopNetDiagnostic("invalid-enemy-health", { victim=victim, args=args })
            end
            return
        end
        local key = victim and enemyKey[victim.ObjectId]
        local mine = MyHero()
        local attacker = args and args.AttackerTable
        local ours = mine and attacker and attacker.ObjectId == mine.ObjectId
        -- Only the host publishes world/enemy/obstacle damage. A client may
        -- observe a second local collision after the host's X3 was applied;
        -- applying that unpublished hit again diverges armor and later HP.
        -- Keep owned player attacks and received damage on their native paths.
        if key and Role()=="client" and args and not args.CoopNetEcho
            and args.EffectName~="CoopNet" and (not ours or Buddy.RoomOwnsRubbleDamage(args)) then return end
        if Buddy.CaptureGunCritical then Buddy.CaptureGunCritical(victim,args,ours,key)end
        local health, armor, shields = victim.Health or 0, victim.HealthBuffer or 0, victim.HitShields or 0
        local result = table.pack(Buddy.nativeDamageEnemy(victim, args))
        key = victim and enemyKey[victim.ObjectId]
        local healthRevision,authoritativeHealth=enemyKeyStats.HostHealthState(victim,key)
        local amount = args and tonumber(args.DamageAmount) or 0
        if key and amount > 0 and not args.CoopNetEcho and args.EffectName ~= "CoopNet"
            and (Role() == "host" or ours) then
            damageStamp = damageStamp + 1
            damageStats.sent = damageStats.sent + 1
            NetSend(Buddy.EncodeDamagePacket(damageStamp,key,args,amount,
                math.floor(math.max(0,health-(victim.Health or 0))*100+0.5),
                math.floor(math.max(0,armor-(victim.HealthBuffer or 0))*100+0.5),math.max(0,shields-(victim.HitShields or 0)),
                healthRevision,authoritativeHealth))
            if damageStats.sent <= 3 or damageStats.sent % 25 == 0 then
                NetLog(string.format("damage: final %d/100 crit=%s to %s (%d)", math.floor(amount * 100 + 0.5),
                    tostring(args.IsCrit == true), key, damageStats.sent))
            end
        end
        return table.unpack(result, 1, result.n)
    end

    Kill = function(victim, triggerArgs)
        -- Смерть врага уезжает соседу отдельным событием.
        --
        -- Без него волны расходятся: у хоста враг умер, поток о нём больше не
        -- рассказывает (мёртвых мы не шлём), и вторая копия остаётся с живым
        -- телом. Замерено - у копий один и тот же энкаунтер с одинаковыми
        -- волнами (`w1:SimpleMelee | w2:HeavyMelee | ...`), но хост уже на
        -- второй волне (`[HeavyMelee,HeavyMelee]`), а клиент застрял на первой
        -- (`[SimpleMelee]`), потому что его SimpleMelee никто не убил.
        --
        -- Уезжает С ОБЕИХ сторон, а не только от хозяина.
        --
        -- Раньше вторая копия пересылала свою смерть пересчётом в урон:
        -- `X <ключ> victim.Health`. Но к моменту `Kill` здоровье уже ноль, и
        -- хозяину уходила ЕДИНИЦА. На `Breakable` с одним здоровьем это
        -- совпадало со смертью и пряталось, на `LightRanged` - нет. Замерено:
        -- `A_Combat07/LightRanged/3` умер у второй копии в 17:47:40 и
        -- продолжал стрелять у хозяина до 17:57:20 (23 выстрела), комната не
        -- закрывалась семь кругов подряд - `live=4` против `live=3`.
        -- Плюс смерть не от своего героя (взрыв `BlastCubeFused`, ловушка)
        -- не пересылалась вообще: условие требовало своего атакующего.
        --
        -- Петли нет: пришедшая смерть добивается в насосе через `realKill`, мимо
        -- этой обёртки (`enemyKeyStats.DoKills`), поэтому обратно ничего не
        -- уходит. Даже если бы ушло - повторное `K` на уже мёртвого врага
        -- отсекается в `OnDeathMessage` по `enemy.IsDead`.
        if victim ~= nil and victim.ObjectId ~= nil then
            local deadKey = enemyKey[victim.ObjectId]
            if deadKey ~= nil then
                NetSend("K " .. deadKey)
            end
        end

        return realKill(victim, triggerArgs)
    end

    local nativeKillEnemy=KillEnemy
    KillEnemy=function(victim,args)
        if Role()=="client" and victim and victim.ObjectId and enemyKey[victim.ObjectId] then
            -- The native unit's death weapon bypasses FireWeaponFromUnit.
            -- Its shot arrives through F; leaving it armed here causes a
            -- second explosion when the replicated death destroys the unit.
            SetUnitProperty({DestinationId=victim.ObjectId,Property="OnDeathWeapon",Value="null"})
            -- The host alone creates souls, fragments and revived units.
            -- Preserve the native death scene and weapon debris, but do not
            -- create a second gameplay unit from client touchdown/death.
            victim.SpawnUnitOnDeath=nil
            victim.SpawnBossOnDeath=nil
            victim.RespawnInPlaceOnDeath=nil
            victim.RespawnAtIdOnDeath=nil
            victim.RespawnOnDeath=nil
        end
        if victim and victim.ObjectId and enemyKey[victim.ObjectId] and not victim.PostFuseRevive
            and not victim.IsBoss and victim.Phases==nil then
            SetUnitProperty({DestinationId=victim.ObjectId,Property="NoAllegiance",Value=true})
            SetThingProperty({DestinationId=victim.ObjectId,Property="StopsProjectiles",Value=false})
        end
        return nativeKillEnemy(victim,args)
    end
    NetLog("damage: relay installed on Damage and Kill")
end


-- Партнёр сообщает, что лежит или встал.
roomSync.OnDowned = function(text)
    local state = string.match(text, "^B ([01])$")
    if state == nil then
        return false
    end

    roomSync.partnerDowned = (state == "1")

    NetLog("down: the partner is " .. (roomSync.partnerDowned and "on the floor" or "back up"))
    return true
end

local function OnDeathMessage(text)
    local key = string.match(text, "^K (%S+)$")
    if key == nil then
        return false
    end

    -- Принимают ОБЕ стороны. Хозяин раньше молча выходил отсюда, и вторая копия
    -- не могла сообщить ни об одной своей смерти - канал был односторонним по
    -- построению. Разбор: `findings/смерть-врага-на-второй-копии.md`.
    if CurrentRun == nil then
        return true
    end

    -- Смерть может прийти раньше, чем враг поднят.
    --
    -- Замерено: в комнате у хозяина осталось 3 врага, у второй копии 4, а после
    -- боя у неё жил лишний `LightRanged`. Это враг, которого хозяин успел убить,
    -- пока приказ на подъём ждал своей комнаты: смерть по неизвестному ключу
    -- отбрасывалась, а приказ потом честно поднимал покойника.
    --
    -- Поэтому ключ запоминается мёртвым, а висящий приказ снимается.
    enemyKeyStats.dead = enemyKeyStats.dead or {}
    enemyKeyStats.dead[key] = true

    if enemyKeyStats.orders ~= nil then
        local kept = {}

        for _, item in ipairs(enemyKeyStats.orders) do
            if item.key ~= key then
                kept[#kept + 1] = item
            end
        end

        enemyKeyStats.orders = kept
    end

    local enemy = enemyByKey[key]
    if enemy == nil or enemy.ObjectId == nil or enemy.IsDead then
        return true
    end

    -- Смерть босса решает только хозяин - своим `Damage`, куда удары второй и
    -- так приходят числом (`X`). Её копия может «убить» раньше: удар хозяина
    -- уезжает запрошенным числом, а у хозяина его съела неуязвимость босса
    -- между атаками. Замерено 28.09 на Мегере дважды: у хозяина удар не прошёл
    -- (приспешники живы, смерти не было), у второй Мегера умерла, её весть
    -- снесла хозяйскую `Destroy` - без смерти, без зачистки приспешников.
    if Role() == "host" and (enemy.IsBoss == true or enemy.Phases ~= nil
        or (EnemyData ~= nil and EnemyData[tostring(enemy.Name)] ~= nil and EnemyData[tostring(enemy.Name)].IsBoss == true)) then
        enemyKeyStats.dead[key] = nil
        NetLog("enemies: the partner reports boss " .. tostring(enemy.Name) .. " dead - boss deaths are decided here, ignored")
        return true
    end

    enemyKeyStats.deaths = enemyKeyStats.deaths + 1
    if enemyKeyStats.deaths <= 3 or enemyKeyStats.deaths % 20 == 0 then
        NetLog("enemies: partner's copy died, killing " .. key .. " (" .. tostring(enemyKeyStats.deaths) .. ")")
    end

    -- Убивает НАСОС, а не этот поток.
    --
    -- Здесь поток приёма пакетов, и работа с игрой его вешает. Замерено ценой
    -- забега: последняя строка Lua второй копии - `enemies: partner's copy died,
    -- killing RoomSimple01/HeavyMelee/2` в 12:12:20, и дальше тишина, при живом
    -- C++ (`state:` шли ещё две минуты). Тем же кончались подъём награды,
    -- разбор комнаты и перестановка дверей.
    enemyKeyStats.toKill = enemyKeyStats.toKill or {}
    enemyKeyStats.toKill[#enemyKeyStats.toKill + 1] = key

    return true
end

-- Состав живых врагов сверяется ЦЕЛИКОМ, а не по событиям смерти.
--
-- Событие теряется по-разному: враг умер до того, как ключ разошёлся; пакет
-- `K` не дошёл; смерть прошла мимо обёртки `Kill`. Замерено 09.09.2026 на паре
-- машин в одной комнате:
--     хозяин WAVE dump live=2 RoomOpening/LightRanged/1=...,4501,4682;
--                             RoomOpening/LightRanged/2=...,4175,4674
--     вторая WAVE dump live=4 те же два ПЛЮС RoomOpening/Swarmer/1 и /2
-- Двое `Swarmer` стояли у второй копии тринадцать минут с неизменными
-- координатами - их у хозяина не было вовсе, и ни одной строки «partner's copy
-- died» она не получила.
--
-- Поэтому хозяин раз в секунду шлёт СПИСОК живых ключей своей комнаты, а
-- вторая копия добивает тех, кого в списке нет. Это чинит весь класс потерь
-- разом: любой пропущенный `K` исправляется следующей же сверкой.
enemyKeyStats.SendLevel = function()
    if Role() ~= "host" or CurrentRun == nil or ActiveEnemies == nil then
        return
    end

    local now = _worldTime or 0
    if now - (enemyKeyStats.levelAt or 0) < 2.0 then
        return
    end
    enemyKeyStats.levelAt = now

    local parts = {}

    for id, thing in pairs(ActiveEnemies) do
        if thing ~= nil and thing.Name ~= nil and enemyKey[id] == nil and IsPlaced(id) then
            local at = GetLocation({ Id = id })
            local okAnim, anim = pcall(GetAnimationName, { Id = id })

            if at ~= nil and okAnim and anim ~= nil then
                local okA, ang = pcall(GetAngle, { Id = id })
                parts[#parts + 1] = string.format("%d,%d=%s@%d",
                    math.floor(at.X), math.floor(at.Y), tostring(anim),
                    math.floor((okA and tonumber(ang)) or 0))
            end
        end
    end

    if #parts > 0 then
        NetSend("B " .. tostring(CurrentRoomName()) .. " " .. table.concat(parts, " "))
    end
end

-- Снаряды прошлой комнаты в счёт не переносятся: на переходе игра гасит их сама
-- (`ExpireProjectiles`, `CombatPresentation.lua:3107`), и события смерти на все
-- до нас не доходят. Считаем комнату заново, как и всё остальное.
enemyKeyStats.WipeShots = function()
    local room = CurrentRoomName()

    if room == enemyKeyStats.shotRoom then
        return
    end

    enemyKeyStats.shotRoom = room
    enemyKeyStats.flying = {}
end

enemyKeyStats.OnLevel = function(text)
    local room, list = string.match(text, "^B (%S+) (.*)$")
    if room == nil then
        return false
    end

    if CurrentRun == nil or Role() == "host" or CurrentRoomName() ~= room then
        return true
    end

    local want = {}
    for chunk in string.gmatch(list or "", "%S+") do
        local x, y, anim, ang = string.match(chunk, "^(-?%d+),(-?%d+)=([^@]+)@(-?%d+)$")
        if x == nil then
            x, y, anim = string.match(chunk, "^(-?%d+),(-?%d+)=(%S+)$")
        end
        if x ~= nil then
            want[x .. "," .. y] = { anim = anim, angle = tonumber(ang) }
        end
    end

    for id, thing in pairs(ActiveEnemies) do
        if thing ~= nil and enemyKey[id] == nil and IsPlaced(id) then
            local at = GetLocation({ Id = id })

            if at ~= nil then
                local place = math.floor(at.X) .. "," .. math.floor(at.Y)
                local item = want[place]
                local anim = item ~= nil and item.anim or nil
                local okNow, now = pcall(GetAnimationName, { Id = id })

                if item ~= nil and item.angle ~= nil then
                    local okMine, mine = pcall(GetAngle, { Id = id })
                    if okMine and math.abs((tonumber(mine) or 0) - item.angle) > 5 then
                        pcall(SetAngle, { Id = id, Angle = item.angle })
                    end
                end

                if anim ~= nil and okNow and now ~= anim then
                    SetAnimation({ DestinationId = id, Name = anim })
                    enemyKeyStats.dressed = (enemyKeyStats.dressed or 0) + 1

                    if enemyKeyStats.dressed <= 5 or enemyKeyStats.dressed % 50 == 0 then
                        NetLog("level: " .. place .. " " .. tostring(now) .. " -> " .. tostring(anim) ..
                            " as the host has it (" .. tostring(enemyKeyStats.dressed) .. ")")
                    end
                end
            end
        end
    end

    return true
end

enemyKeyStats.SendRoster = function()
    if Role() ~= "host" or CurrentRun == nil or ActiveEnemies == nil then
        return
    end

    local now = _worldTime or 0
    if now - (enemyKeyStats.rosterAt or 0) < 1.0 then
        return
    end
    enemyKeyStats.rosterAt = now

    local keys = {}
    for key, enemy in pairs(enemyByKey) do
        local id = enemy and enemy.ObjectId
        if key ~= nil and enemy ~= nil and not enemy.IsDead and not enemy.CoopNetEmitter
            and (enemy.Health==nil or (tonumber(enemy.Health) or 0)>0 or enemy.PostFuseRevive)
            and IsPlaced(id) then
            local at = GetLocation({ Id = id })
            keys[#keys + 1] = string.format("%s@%s@%d@%d", key, tostring(enemy.Name),
                math.floor((at and at.X) or 0), math.floor((at and at.Y) or 0))
        end
    end

    NetSend("L " .. tostring(CurrentRoomName()) .. " " .. table.concat(keys, " "))
end

enemyKeyStats.OnRoster = function(text)
    local room, list = string.match(text, "^L (%S+) ?(.*)$")
    if room == nil then
        return false
    end

    if CurrentRun == nil or Role() == "host" or CurrentRoomName() ~= room then
        return true
    end

    if enemyKeyStats.authorityRetirements then return true end

    local alive = {}
    local roster = {}
    for chunk in string.gmatch(list or "", "%S+") do
        local key, name, x, y = string.match(chunk, "^([^@]+)@([^@]+)@(-?%d+)@(-?%d+)$")
        if key == nil then
            key = chunk
        end
        alive[key] = true
        if name ~= nil then
            roster[key] = { name = name, x = tonumber(x), y = tonumber(y) }
        end
    end

    -- Недостающих поднимаем сами: приказ мог прийти до того, как эта копия
    -- вошла в комнату, и тогда врага у неё нет вовсе.
    for key, item in pairs(roster) do
        if enemyKeyStats.dead and enemyKeyStats.dead[key] then enemyKeyStats.BindDeadPreplacedFuse(key,item.name,item.x,item.y) end
        if enemyByKey[key] == nil
            and not (enemyKeyStats.dead ~= nil and enemyKeyStats.dead[key])
            and enemyKeyStats.Ready ~= nil and enemyKeyStats.Ready(room)
            and enemyKeyStats.Spawn ~= nil then
            TakeEnemyKey(key, item.name, item.x, item.y)

            if enemyByKey[key] == nil then
                enemyKeyStats.Spawn(key, item.name, item.x, item.y)
                enemyKeyStats.late = (enemyKeyStats.late or 0) + 1

                if enemyKeyStats.late <= 5 or enemyKeyStats.late % 20 == 0 then
                    NetLog("enemies: " .. key .. " was missing here, raised from the host's list (" ..
                        tostring(enemyKeyStats.late) .. ")")
                end
            end
        end
    end

    enemyKeyStats.toKill = enemyKeyStats.toKill or {}
    enemyKeyStats.dead = enemyKeyStats.dead or {}
    enemyKeyStats.unmatched=enemyKeyStats.unmatched or {}
    enemyKeyStats.cull=enemyKeyStats.cull or {}
    if enemyKeyStats.Ready(room) then
        for id,enemy in pairs(ActiveEnemies or {}) do
            if enemy.DamageType=="Enemy" and not enemy.IsDead and enemyKey[id]==nil
                and not enemy.IsBoss and enemy.Phases==nil then
                local since=enemyKeyStats.unmatched[id]
                if since==nil then enemyKeyStats.unmatched[id]=_worldTime or 0
                elseif (_worldTime or 0)-since>=2 then enemyKeyStats.cull[id]=enemy end
            else enemyKeyStats.unmatched[id]=nil end
        end
    end

    for key, enemy in pairs(enemyByKey) do
        -- Боссов этой сверкой не снимаем: смерть босса приходит только вестью
        -- хозяина (`K`). Между фазами у хозяина здоровье босса 0 (`Combat.lua:
        -- 816-820`), и в список живых он не попадает - замерено 28.09 на Аиде:
        -- `D_Boss01/Hades/1 is not on the host's list any more, taking it out`
        -- на смене фаз, у второй Аида не стало, а хозяин дрался со второй фазой.
        local boss = enemy ~= nil and (enemy.IsBoss == true or enemy.Phases ~= nil
            or (EnemyData ~= nil and EnemyData[tostring(enemy.Name)] ~= nil and EnemyData[tostring(enemy.Name)].IsBoss == true))
        if not alive[key] and not boss and enemy ~= nil and enemy.ObjectId ~= nil and not enemy.IsDead
            and string.find(key, room .. "/", 1, true) == 1 then
            enemyKeyStats.dead[key] = true
            enemyKeyStats.toKill[#enemyKeyStats.toKill + 1] = key
            enemyKeyStats.stale = (enemyKeyStats.stale or 0) + 1

            if enemyKeyStats.stale <= 5 or enemyKeyStats.stale % 20 == 0 then
                NetLog("enemies: " .. key .. " is not on the host's list any more, taking it out (" ..
                    tostring(enemyKeyStats.stale) .. ")")
            end
        end
    end

    return true
end

function enemyKeyStats.CullUnkeyed()
    local queue=enemyKeyStats.cull or {}
    enemyKeyStats.cull={}
    for id,enemy in pairs(queue) do
        if Role()=="client" and CurrentDeathAreaRoom==nil and enemyKey[id]==nil
            and ActiveEnemies and ActiveEnemies[id]==enemy and not enemy.IsDead then
            -- An unmatched local spawn has no counterpart on the authoritative
            -- roster. No loot, death power or replacement may come from it.
            enemy.IsDead=true
            enemy.Health=0
            SetUnitProperty({DestinationId=id,Property="NoAllegiance",Value=true})
            SetThingProperty({DestinationId=id,Property="StopsProjectiles",Value=false})
            CleanupEnemy(enemy)
            ActiveEnemies[id]=nil
            if RequiredKillEnemies then RequiredKillEnemies[id]=nil end
            if MapState and MapState.ActiveObstacles then MapState.ActiveObstacles[id]=nil end
            Destroy({Id=id})
            NetLog("enemies: culled unmatched local " .. tostring(enemy.Name) .. " id=" .. id)
        end
    end
end

local function OnDamageMessage(text)
    local stamp,key,centi,crit,weapon,health,armor,shields,revision,authoritativeHealth,sourceKind,sourceName=
        string.match(text,"^X5 (%d+) (%S+) (%d+) ([01]) (%S+) (%d+) (%d+) (%d+) (%d+) (-?%d+) ([PNW]) (%S+)$")
    if stamp then
        if authoritativeHealth=="-1" then revision,authoritativeHealth=nil,nil end
    else
        stamp,key,centi,crit,weapon,health,armor,shields,revision,authoritativeHealth=
            string.match(text,"^X4 (%d+) (%S+) (%d+) ([01]) (%S+) (%d+) (%d+) (%d+) (%d+) (%d+)$")
    end
    if stamp==nil then stamp,key,centi,crit,weapon,health,armor,shields=
        string.match(text, "^X3 (%d+) (%S+) (%d+) ([01]) (%S+) (%d+) (%d+) (%d+)$")end
    if stamp == nil then stamp, key, centi, crit, weapon = string.match(text, "^X2 (%d+) (%S+) (%d+) ([01]) (%S+)$") end
    if stamp == nil then stamp, key, centi = string.match(text, "^X (%d+) (%S+) (%d+)$") end
    if stamp == nil then
        return false
    end
    -- Урон приходит в сотых (см. отправку в обёртке `Damage`).
    local amount = tonumber(centi) / 100

    -- Урон принимают ОБЕ стороны.
    --
    -- Здесь стояло `Role() ~= "host"` - остаток схемы, где урон слала только
    -- вторая копия. Отправку я сделал двусторонней, а приём остался
    -- односторонним, и удары хозяина уходили в пустоту: замерено, `damage: sent
    -- 20 to RoomSimple01/SimpleMelee/1` у хозяина, вспышка и тряска у него же
    -- по пять раз, а у второй копии ни одной строки - при том, что ключ врага и
    -- его координаты у обеих совпадали (`RoomSimple01/SimpleMelee/1=SimpleMelee,
    -- 7186,3661`).
    if CurrentRun == nil then
        return true
    end

    -- Пакеты UDP приходят и по два раза; свой ключ дедупликации - потому что в
    -- движке его нет.
    local seen = stamp .. "/" .. key
    if damageSeen[seen] then
        return true
    end

    damageSeen[seen] = true

    local enemy = enemyByKey[key]
    if not string.find(key, tostring(CurrentRoomName()).."/", 1, true)
        or (enemy and (enemy.IsDead or (enemy.Health and enemy.Health <= 0))) then return true end

    damageStats.taken = damageStats.taken + 1
    if damageStats.taken <= 3 or damageStats.taken % 25 == 0 then
        NetLog(string.format("damage: partner hit %s for %s, enemy was at %s (%d)", key, amount,
            tostring(enemy and enemy.Health), damageStats.taken))
    end

    -- Тем же вызовом, что и сама игра: тогда честно отработают неуязвимость,
    -- показ удара и смерть. Атакующий подставляется явно - для сетевого удара
    -- поле пустое, а без него ветка внутри пойдёт не туда.
    -- Урон тоже наносит насос: тот же поток приёма, та же беда.
    enemyKeyStats.toHurt = enemyKeyStats.toHurt or {}
    enemyKeyStats.toHurt[#enemyKeyStats.toHurt + 1] = { key = key, amount = tonumber(amount), crit = crit == "1", weapon = weapon ~= "-" and weapon or nil,
        delta = health and {health=tonumber(health)/100, armor=tonumber(armor)/100, shields=tonumber(shields)} or nil,
        healthRevision=Role()=="client"and revision and tonumber(revision)or nil,
        sourceKind=sourceKind,sourceName=sourceName and sourceName~="-"and sourceName or nil,
        authoritativeHealth=authoritativeHealth and tonumber(authoritativeHealth)/100 or nil,
        room=tostring(CurrentRoomName()), at=_worldTime or 0 }

    return true
end

local function OnEnemyMessage(text)
    local room,body=string.match(text,"^N2 (%S+) (.+)$")
    local modern=room~=nil
    if room==nil then room,body=string.match(text,"^N (%S+) (.+)$")end
    if room == nil then
        return false
    end

    if Role() ~= "client" or CurrentRun == nil or CurrentRoomName() ~= room then
        return true
    end

    local now = _worldTime or 0

    for chunk in string.gmatch(body, "[^;]+") do
        local key,x,y,a,hp,revision,clip
        if modern then key,x,y,a,hp,revision,clip=string.match(chunk,"^(.-),(-?%d+),(-?%d+),(-?%d+),(%d+),(%d+),(.+)$")
        else key,x,y,a,hp,clip=string.match(chunk,"^(.-),(-?%d+),(-?%d+),(-?%d+),(-?%d+),(.+)$")end
        local enemy = key ~= nil and enemyByKey[key] or nil

        if enemy == nil then
            enemyStats.missing = enemyStats.missing + 1
            if enemyStats.missing <= 3 or enemyStats.missing % 100 == 0 then
                NetLog("enemies: no local match for " .. tostring(key) .. " (" .. tostring(enemyStats.missing) .. ")")
            end
        elseif enemy.ObjectId ~= nil and not enemy.IsDead and IsPlaced(enemy.ObjectId) then
            enemyStats.seen = enemyStats.seen + 1
            SilenceAI(enemy)

            -- Позиция только записывается в буфер: тело двигает ShowEnemies,
            -- каждый кадр и понемногу. Приказов движения зеркалу больше не даём
            -- вовсе - именно они и дёргали картинку.
            RecordEnemyPoint(enemy.ObjectId, tonumber(x), tonumber(y), now)
            SetGoalAngle({ Id = enemy.ObjectId, Angle = tonumber(a) })

            -- Анимация теперь целиком хозяйская - и удар, и походка.
            --
            -- Раньше локомоцию ставить было нельзя: тело вёл `Move`, движок сам
            -- играл походку, и присланный клип поверх неё мельтешил. Теперь тело
            -- не ведётся ничем, движок про его движение не знает и походку не
            -- включит - значит её должны поставить мы. Ставим по-прежнему только
            -- при смене имени: тот же клип, посланный заново, начался бы с
            -- первого кадра, и это была бы дрожь.
            local playing = GetAnimationName({ Id = enemy.ObjectId })

            if clip ~= nil and clip ~= "-" and playing ~= clip then
                SetAnimation({ Name = clip, DestinationId = enemy.ObjectId })
            end

            -- Здоровье ОТРАЖАЕТСЯ числом, а не добивается уроном.
            --
            -- Раньше здесь звался Damage, и это убивало всю комнату за секунду:
            -- вызов шёл через нашу же обёртку, атакующим значился свой герой,
            -- обёртка честно слала хозяину "X" - тот вычитал столько же у себя,
            -- присылал здоровье ещё ниже, мы вычитали снова. Петля обратной
            -- связи: два-три круга по сети - и враг мёртв, не получив ни одного
            -- удара от людей. Заказчик это и видел: "враги сразу убивались при
            -- заходе, просто дохли мгновенно".
            --
            -- Здоровье - величина хозяина, у нас это показание. Реакцию на удар
            -- играет клип из того же пакета, смерть приходит событием "K" и
            -- проводится настоящим Kill (лут, счётчик зачистки, волны). Ноль
            -- сюда не пишется никогда: тело с нулём здоровья и без смерти -
            -- ровно та дыра, ради которой раньше и звали Damage.
            --
            -- Отражается в ОБЕ стороны, а не только вниз. Замерено на живом
            -- бою: один и тот же SimpleMelee стоял у хоста со 184 здоровья, у
            -- клиента со 160 - основа у копий разошлась ещё на спавне. Раз
            -- число хозяйское, брать его надо целиком, иначе полосы над врагом
            -- не сойдутся никогда (findings/здоровье-и-дрожь-врага.md).
            local beforeHealth=enemy.Health
            local want=tonumber(hp)
            if modern then
                enemyKeyStats.ApplyHostHealth(enemy,key,want and want/100,tonumber(revision))
            elseif want~=nil and want>0 and enemy.Health~=nil then enemy.Health=want end

            if beforeHealth~=nil and enemy.Health~=beforeHealth then
                local lost=beforeHealth-enemy.Health

                -- Полоска над врагом тоже не опрашивается сама: её рисует
                -- UpdateHealthBar (CombatPresentation.lua:560), и без Force она
                -- выходит сразу, если урон нулевой. Иначе враг стоит с полной
                -- полосой при половине здоровья.
                if UpdateHealthBar ~= nil then
                    -- Модуль, а не разность со знаком: здоровье теперь может и
                    -- вырасти (основа у копий разная), а отрицательный «урон»
                    -- в презентацию отдавать незачем - её дело перерисовать.
                    pcall(thread, UpdateHealthBar, enemy, math.abs(lost), { Force = true })
                end
            end
        end
    end

    return true
end

-- The partner told us where they are. Nothing else in this message is needed:
-- their hero is played here by their input, so this is only the check that the
-- two simulations have not walked apart.
--
-- `partnerHealth` объявлена выше, у обёртки урона: она нужна и там, и здесь.

-- Самый свежий пакет партнёра, ещё не применённый.
--
-- Их накапливается по несколько на такт, и применять их подряд нельзя: каждый
-- следующий выглядит пришедшим за нулевое время, скорость партнёра читается как
-- ноль, а тело получает несколько коррекций в одном кадре. Для старого потока
-- это уже было сделано, для нового - нет, и это второй источник тех же рывков.
local pendingPartner = nil

-- Оба человека приходят в комнату на ОДНУ точку, и это надо разводить.
--
-- Каждая копия ставит своего героя в штатную точку входа - ту же самую, потому
-- что комната одна и та же. Значит координаты, которыми обмениваются копии,
-- поначалу совпадают, и зеркало партнёра подтягивается ровно туда, где стоит
-- свой герой: два персонажа слипаются в одного. Это и было видно на экране.
--
-- Разводит их та копия, которая присоединилась: её человек занимает место
-- второго игрока, а зеркало хоста - место первого. После этого раскладка на
-- обеих машинах одинаковая, и дальше их разводит уже сам ввод.
local splitRoom = nil

local function SplitSpawns()
    if Role() ~= "client" or CurrentRun == nil then
        return
    end

    local room = CurrentRoomName()
    if room == nil or splitRoom == room then
        return
    end

    local mine = MyHero()
    local partner = rawget(CurrentRun, "Hero2")
    if mine == nil or partner == nil or mine.ObjectId == nil or partner.ObjectId == nil then
        return
    end

    if not IsPlaced(mine.ObjectId) or not IsPlaced(partner.ObjectId) then
        return
    end

    local a = GetLocation({ Id = mine.ObjectId })
    local b = GetLocation({ Id = partner.ObjectId })
    if a == nil or b == nil or type(a.X) ~= "number" or type(b.X) ~= "number" then
        return
    end

    splitRoom = room

    Teleport({ Id = mine.ObjectId, DestinationId = mine.ObjectId, OffsetX = b.X - a.X, OffsetY = b.Y - a.Y })
    Teleport({ Id = partner.ObjectId, DestinationId = partner.ObjectId, OffsetX = a.X - b.X, OffsetY = a.Y - b.Y })

    NetLog(string.format("spawn: swapped places in %s - mine to %.0f,%.0f, partner to %.0f,%.0f",
        room, b.X, b.Y, a.X, a.Y))
end

local function OnPartnerMessage(text)
    -- `Q` — про СОСЕДА, и приходит только клиенту: соседа ведёт хозяин, значит
    -- правда о нём там. У клиента сосед — это тело, которым играет он сам,
    -- поэтому точка ставится его собственному герою.
    if Buddy.HOST_DRIVES and string.sub(text, 1, 2) == "Q " and Role() == "client" then
        local room, x, y = string.match(text, "^Q (%S+) (-?%d+) (-?%d+)")
        -- `Q <ключ> <эффект> <оружие>` - статус врага от хозяина
        -- (`loot.OnStatus`), не точка. Раньше этот разбор глотал любое `Q`:
        -- замерено 28.09, хозяин `status: told the partner about
        -- ArmorBreakStun` 7 раз, у второй `status: put` - 0.
        if room == nil then
            return false
        end
        if CurrentRun ~= nil and CurrentRoomName() == room then
            local mine = MyHero()
            if mine ~= nil and mine.ObjectId ~= nil and IsPlaced(mine.ObjectId) then
                Correct(mine.ObjectId, tonumber(x), tonumber(y), _worldTime or 0)
            end
        end
        return true
    end

    if string.sub(text, 1, 2) ~= "P " then
        return false
    end

    pendingPartner = text
    return true
end

function Buddy.ReadMotion(text)
  local base, rest = text:match("^(.-) M1 (.-)$")
  if not base then
    if text:find(" M1 ", 1, true) then
      return nil
    end
    return text, nil
  end
  local seq, vx, vy, serial, age = rest:match("^(%S+) (%S+) (%S+) (%S+) (%S+)$")
  if not seq then return nil end
  seq = tonumber(seq)
  vx = tonumber(vx)
  vy = tonumber(vy)
  serial = tonumber(serial)
  age = tonumber(age)
  if not seq or not vx or not vy or not serial or not age then return nil end
  if seq <= 0 or seq ~= math.floor(seq) or seq >= 9007199254740992 then return nil end
  if serial <= 0 or serial ~= math.floor(serial) or serial >= 9007199254740992 then return nil end
  if vx ~= vx or vy ~= vy or vx == math.huge or vx == -math.huge or vy == math.huge or vy == -math.huge then return nil end
  if vx*vx+vy*vy > 1101*1101 then return nil end
  if age ~= age or age == math.huge or age == -math.huge or age < 0 or age > 60 then return nil end
  return base, {seq = seq, vx = vx, vy = vy, serial = serial, age = age}
end

function Buddy.AcceptMotion(meta)
  if meta == nil then return true end
  local last = Buddy.mrx
  if last then
    if meta.seq <= last.seq or meta.serial < last.serial then return false end
  end
  Buddy.mrx = meta
  return true
end

function Buddy.MotionClip(meta,clip,changed,isHit,now) if not meta or isHit then return true end
    if Buddy.motionVisual and Buddy.motionVisual.serial==meta.serial then return false end
    Buddy.motionVisual={serial=meta.serial,clip=clip,startedAt=now-meta.age}
    if meta.age>0.35 and string.find(clip,"Charge",1,true)==nil and (string.find(clip,"Attack",1,true) or string.find(clip,"Fire",1,true)) then return false end
    return true end

local function ApplyPartnerMessage(text)
    local base,meta=Buddy.ReadMotion(text); if not base then return false end; text=base
    local room, x, y, a, hp, clip, sent, dash, weapon, ddx, ddy, placement, hit, version, move = string.match(text,
        "^P (%S+) (%S+) (%S+) (-?%d+) (-?%d+) (%S+) (%S+) (%d+) (%S+) (%S+) (%S+) (%d+) (%d+) (%d+) (%S+)$")
    if room == nil then
        room, x, y, a, hp, clip, sent, dash, weapon, ddx, ddy, placement, hit, version = string.match(text,
            "^P (%S+) (%S+) (%S+) (-?%d+) (-?%d+) (%S+) (%S+) (%d+) (%S+) (%S+) (%S+) (%d+) (%d+) (%d+)$")
    end
    if room == nil then
        room, x, y, a, hp, clip, sent, dash, weapon, ddx, ddy, placement, hit = string.match(text,
            "^P (%S+) (%S+) (%S+) (-?%d+) (-?%d+) (%S+) (%S+) (%d+) (%S+) (%S+) (%S+) (%d+) (%d+)$")
    end
    if room == nil then
        room, x, y, a, hp, clip, sent, dash, weapon, ddx, ddy, placement = string.match(text,
            "^P (%S+) (%S+) (%S+) (-?%d+) (-?%d+) (%S+) (%S+) (%d+) (%S+) (%S+) (%S+) (%d+)$")
    end
    if room == nil then
        room, x, y, a, hp, clip, sent, dash, weapon, ddx, ddy = string.match(text,
            "^P (%S+) (%S+) (%S+) (-?%d+) (-?%d+) (%S+) (%S+) (%d+) (%S+) (%S+) (%S+)$")
    end
    if room == nil then
        room, x, y, a, hp, clip, sent, dash, weapon = string.match(text,
            "^P (%S+) (%S+) (%S+) (-?%d+) (-?%d+) (%S+) (%S+) (%d+) (%S+)$")
    end
    if room == nil then
        room, x, y, a, hp, clip, sent = string.match(text,
            "^P (%S+) (%S+) (%S+) (-?%d+) (-?%d+) (%S+) (%S+)$")
    end
    if room == nil then
        room, x, y, a, hp, clip = string.match(text,
            "^P (%S+) (-?%d+) (-?%d+) (-?%d+) (-?%d+) (%S+)$")
    end
    if room == nil then
        return false
    end

    if CurrentRun == nil or CurrentRoomName() ~= room then
        return true
    end

    local partner = rawget(CurrentRun, "Hero2")
    if partner ~= nil and partner.ObjectId ~= nil then
        if not Buddy.AcceptMotion(meta) then return true end
        MarkOther(partner.ObjectId)
        local sampled = Buddy.OwnerSampleTime(tonumber(sent), room, _worldTime or 0)
        Correct(partner.ObjectId, tonumber(x), tonumber(y), sampled)
        local history = Buddy.hist[partner.ObjectId]
        local point = history ~= nil and history[#history] or nil
        if point ~= nil and point.t == sampled then
            point.clip, point.angle = clip, tonumber(a)
            point.dash, point.weapon = tonumber(dash), weapon
            point.version = tonumber(version)
            point.move = tonumber(move) and tonumber(move) >= 0 and tonumber(move) or nil
            point.ddx, point.ddy = tonumber(ddx), tonumber(ddy)
            if point.t == sampled then
              if meta then
                point.vx = meta.vx
                point.vy = meta.vy
                point.serial = meta.serial
                point.age = meta.age
                point.placement = tonumber(placement)
              else
                point.vx = nil
                point.vy = nil
                point.serial = nil
                point.age = nil
                point.placement = tonumber(placement)
              end
            end
        end
        local track = bodyTrack[partner.ObjectId]
        if track ~= nil then track.ownerPlacement = tonumber(placement) or 0 end
        local clipChanged = Buddy.partnerClip ~= clip
        local hitSerial = tonumber(hit)
        local hitChanged = hitSerial ~= nil and hitSerial > 0 and Buddy.partnerHitSerial ~= nil
            and hitSerial ~= Buddy.partnerHitSerial
        if hitSerial ~= nil then Buddy.partnerHitSerial = hitSerial end
        if hitChanged then
            SetAnimation({ Name = partner.DamagedAnimation or "ZagreusOnHit", DestinationId = partner.ObjectId })
            NetLog("reaction: partner impact " .. tostring(hitSerial))
        end
        local isHitClip = clip ~= nil and string.find(clip, "OnHit", 1, true) ~= nil
        local legacyHitChanged = clipChanged or (tonumber(hp) ~= nil and partnerHealth ~= nil and tonumber(hp) < partnerHealth)
        Buddy.partnerClip = clip
        Buddy.partnerClipAt = _worldTime or 0

        -- Куда партнёр смотрит, ставится явно, потому что через пад это не
        -- передаётся вообще. Проверено: правый стик героя не разворачивает -
        -- угол на хосте держался 297 при прицеле вправо, влево и вверх, ни
        -- разу не сдвинувшись. Значит человек целится мышью, а его зеркало
        -- умеет смотреть только туда, куда бежит: он бьёт в одну сторону, а на
        -- чужом экране повёрнут в другую.
        --
        -- Но только СТОЯЩЕМУ телу. Бегущее разворачивает сама ходьба
        -- (`SmoothBodies` ведёт зеркало `Move`-ом), и навязанный сверху угол с
        -- ней дерётся - замерено расхождение до 170 градусов на бегу при
        -- точном совпадении в покое.
        local facing = tonumber(a)
        if facing ~= nil and PartnerSpeed(partner.ObjectId) < 40 then
            FaceTo(partner.ObjectId, facing)
        end

        -- Здоровье партнёра - не наше дело считать, а наше дело показывать.
        -- Оба боя идут порознь, так что урон у них разный; правда та, что
        -- на машине хозяина героя. Пишется так же, как это делает сама игра
        -- (Combat.lua:792 - обычное поле), и только на изменение.
        -- Анимация поверх ввода, но только когда она РАЗОШЛАСЬ.
        --
        -- Анимация партнёра теперь приходит ЦЕЛИКОМ, включая походку.
        --
        -- Пока чужие нажатия применялись к телу, локомоцию ставить было нельзя:
        -- движок вёл тело сам и играл походку, а присланный клип поверх неё
        -- мельтешил. Нажатия к чужому телу больше не применяются
        -- (net.cpp, kDriveRemoteBodyFromInput = false), тело двигает только
        -- буфер позиций, и походку теперь никто, кроме нас, не поставит.
        --
        -- Ставим по-прежнему только при смене имени: тот же клип, посланный
        -- заново, начался бы с первого кадра, и это была бы дрожь.
        -- Локомоцию клипом НЕ ставим: 03.10 на стенде пробовали - движок по
        -- нулевой скорости (тело везёт телепорт) возвращает `ZagreusStop` в
        -- каждом кадре, а мы - `ZagreusStart`, 30 раз в секунду друг против
        -- друга. Походку даёт `Move` (`SmoothBodies`), под настоящую скорость.
        local shotClip = clip ~= nil and (string.find(clip, "Attack", 1, true)
            or string.find(clip, "Parry", 1, true) or string.find(clip, "Fire", 1, true))
        local shotPending = Buddy.shots ~= nil and #Buddy.shots > 0
        -- Charge belongs to the next action, even while the previous shot's
        -- native fire animation is protected. Suppressing it loses the entire
        -- phase because partnerClip is already advanced by this packet.
        local chargeClip = clip ~= nil and string.find(clip, "Charge", 1, true) ~= nil
        local shotOwnsClip = shotClip and not chargeClip
            and (shotPending or (_worldTime or 0) < (Buddy.shotVisualUntil or -1))
        local motionOK=Buddy.MotionClip(meta,clip,clipChanged,isHitClip,_worldTime or 0)
        if clip ~= nil and clip ~= "-" and not IsLocomotion(clip)
        and motionOK and (clipChanged or (isHitClip and legacyHitChanged) or (meta and not isHitClip))
            and not shotOwnsClip
            and (not isHitClip or (hitSerial == nil and legacyHitChanged))
            and not (NetUnitInput ~= nil and rawget(_G, "COOP_NATIVE_MOTION") ~= false
                and Buddy.IsNativeDashClip(clip)) then
            local playing = GetAnimationName({ Id = partner.ObjectId })
            if playing ~= clip then
                SetAnimation({ Name = clip, DestinationId = partner.ObjectId })
            end
        end

        local health = tonumber(hp)

        -- Здоровье партнёра запоминается на КАЖДОМ пакете.
        --
        -- Раньше запись стояла внутри "если приехавшее число отличается от
        -- местного" - а пока оба целы, оно не отличается никогда, и переменная
        -- оставалась пустой всю игру. От неё зависит признак "партнёр по сети
        -- жив", а значит и перехват смерти: он ни разу не сработал, потому что
        -- при живом партнёре признак был пуст. Замерено - герой хоста погиб
        -- ровно по-старому: оба слота стали показывать одно тело 39999, а на
        -- клиенте партнёр уехал на -4265,4347 с нулём здоровья.
        if health ~= nil then
            if partnerHealth ~= health then
                NetLog("health: partner at " .. tostring(health))
            end

            partnerHealth = health
        end

        if health ~= nil and partner.Health ~= health then
            partner.Health = health

            -- Число само по себе на экране не появляется.
            --
            -- Полосу здоровья игра не опрашивает каждый кадр: UpdateHealthUI
            -- (UIScripts.lua:499) зовут явно из мест, где здоровье поменялось -
            -- урон, лечение, вход в комнату. Здоровье, приехавшее по сети, ни в
            -- одно из этих мест не попадает, поэтому полоса напарника стояла
            -- полной, сколько бы он ни получал. Заказчик это и видел: "хп на
            -- экране второго игрока нет ни своего ни напарника".
            --
            -- Зовём глобальную UpdateHealthUI: форк её перехватил
            -- (TN_CoopMod/hooks/UIHooks.lua:69, CreateSimpleHook) и обновляет
            -- обе полосы - свою и второго игрока, каждую в контексте её героя.
            if UpdateHealthUI ~= nil then
                pcall(UpdateHealthUI)
            end
        end
    end

    return true
end

-- Kept, but switched off, and it is worth saying why.
--
-- This relay existed because a mirrored body had no controller behind it and so
-- never swung on its own: the host reported each shot and this side fired the
-- same weapon by hand, without the wind-up animation the engine plays for a
-- real swing. Now that both heroes are played by pads on both machines, the
-- attack button crosses the wire with everything else and the engine swings the
-- weapon itself - wind-up, arc and all. Firing it again from here would land a
-- second hit for every one the player made.
local RELAY_ATTACKS = false

local attacksHooked = false

local function InstallAttackRelay()
    if not RELAY_ATTACKS or attacksHooked or OnWeaponFired == nil then
        return
    end

    attacksHooked = true

    OnWeaponFired({
        function(triggerArgs)
            if Role() ~= "host" or CurrentRun == nil or triggerArgs == nil then
                return
            end

            local owner = triggerArgs.OwnerTable
            local slot = owner ~= nil and owner.ObjectId ~= nil and slotOf[owner.ObjectId] or nil

            if slot == nil or triggerArgs.name == nil then
                return
            end

            NetSend("A " .. tostring(slot) .. " " .. tostring(triggerArgs.name))
            NetLog("attack: player " .. tostring(slot) .. " fired " .. tostring(triggerArgs.name))
        end
    })

    NetLog("attacks: relay installed")
end

-- Удары, выстрелы и броски напарника летят туда, куда он целится.
--
-- Раньше зеркало било по нажатию кнопки напарника в ближайшего к себе врага
-- (`Buddy.Swing`): заказчик 30.09 - «это же самое важное, куда он стреляет».
-- Теперь владелец шлёт каждый свой выстрел, как его сделала игра: имя оружия
-- (с номером удара серии, рывковым и особым) и точку прицела `TargetX/TargetY`
-- из `OnWeaponFired`. Зеркало повторяет его так же, как игра повторяет
-- выстрел в точку для даров героя: невидимая цель `InvisibleTarget` в этой
-- точке и `FireWeaponFromUnit` в неё (`Powers.lua:41-44`). Разбор -
-- `findings/прицел-напарника.md`.
--
-- Не уезжают: рывок (тело двигает пересылка положения) и оружия даров - их
-- везёт `O` (`Buddy.PowerIsRelayed`).
Buddy.AIM_FALLBACK = 400 -- px; точка по направлению взгляда, если игра точку не дала
Buddy.AIM_TARGET_LIFE = 1.5 -- с; невидимая цель живёт дольше заряда натяжения

function Buddy.ShotIsMine(hero, weapon)
    if hero == nil or weapon == nil then return false end
    -- These linked gun upgrades are Lua emissions from a spawned orb, not
    -- controller attacks from the hero. O retains FireFromTarget and @GB;
    -- AM's facing fallback would move their native birth point to the player.
    if weapon == "GunBombWeapon" or weapon == "GunBombImmolation" then return false end
    if WeaponSets ~= nil and Contains(WeaponSets.HeroRushWeapons or {}, weapon) then return false end
    -- Pre-equipped boon weapons also appear in Hero.Weapons. Only the native
    -- attack/cast roots belong to AM; powers retain their full O arguments.
    for root in pairs(hero.Weapons or {}) do
        if Contains((WeaponSets or {}).HeroAllWeapons or {}, root)
            or ((WeaponSets or {}).HeroWeaponSets or {})[root] ~= nil then
            local pending,seen={root},{}
            while #pending>0 do
                local name=table.remove(pending)
                if not seen[name] then
                    if name==weapon then return true end
                    seen[name]=true
                    for _,sets in ipairs({(WeaponSets or {}).HeroWeaponSets or {},(WeaponSets or {}).LinkedWeaponUpgrades or {}}) do
                        for _,linked in pairs(sets[name] or {}) do pending[#pending+1]=linked end
                    end
                end
            end
        end
    end
    return false
end

function Buddy.InstallShotRelay()
    if Buddy.shotHooked or OnWeaponFired == nil then
        return
    end
    Buddy.shotHooked = true

    OnWeaponFired({ function(t)
        if t == nil or t.OwnerTable == nil or t.name == nil or CurrentRun == nil then
            return
        end
        local hero = MyHero()
        if hero == nil or t.OwnerTable.ObjectId ~= hero.ObjectId or Buddy.mirrorFire then return end
        if WeaponSets ~= nil and Contains(WeaponSets.HeroRushWeapons or {}, t.name) then
            Buddy.SendBoons()
            -- A serial distinguishes consecutive dashes with the same clip.
            Buddy.dashSerial = (Buddy.dashSerial or 0) + 1
            Buddy.ownerDashStart={room=CurrentRun.CurrentRoom,at=_worldTime or 0}
            Buddy.dashWeapon = t.name
            Buddy.dashVersion = Buddy.boonVersion
            Buddy.dashPublished = Buddy.dashSerial
            Buddy.dashDelta = nil
            return
        end
        if not Buddy.ShotIsMine(hero, t.name) then
            Buddy.PublishPower(t.name,t.Volley,t)
            return
        end
        -- Publish newly selected hammer/boon properties before their first shot.
        Buddy.SendBoons()

        local x, y = t.TargetX, t.TargetY
        local from = "target"
        -- The fired callback precedes native projectile creation. Reserve the
        -- action now; resolve its immutable birth point on the next update.
        local frame=NetWeaponFireFrame and type(t.Volley)=="number" and {pendingOwner=hero.ObjectId,volley=t.Volley} or nil
        if type(x) ~= "number" or type(y) ~= "number" or (x == 0 and y == 0) then
            local at = GetLocation({ Id = hero.ObjectId })
            local angle = GetAngle({ Id = hero.ObjectId })
            if at == nil or type(at.X) ~= "number" or type(angle) ~= "number" then
                return
            end
            x = at.X + math.cos(math.rad(angle)) * Buddy.AIM_FALLBACK
            y = at.Y - math.sin(math.rad(angle)) * Buddy.AIM_FALLBACK
            from = "facing"
        end

        local chargeTime = GetWeaponDataValue({ Id = hero.ObjectId, WeaponName = t.name, Property = "ChargeTime" })
        local chargeRemaining = GetWeaponProperty({ Id = hero.ObjectId, WeaponName = t.name, Property = "ChargeTimeRemaining" })
        local dashAttack
        local dashStart=Buddy.ownerDashStart
        if t.name=="SwordWeaponDash" and dashStart and dashStart.room==CurrentRun.CurrentRoom then
            local elapsed=(_worldTime or 0)-dashStart.at
            if elapsed>=0 and elapsed<=0.5 then
                dashAttack={serial=Buddy.dashSerial,milliseconds=math.floor(elapsed*1000+0.5)}
            end
        end
        Buddy.PublishAim(t.name,x,y,t.Volley,
            type(chargeTime) == "number" and chargeTime or 0,
            type(chargeRemaining) == "number" and chargeRemaining or 0, Buddy.OwnerMoveFraction(hero.ObjectId),frame,t.IsPerfectCharge==true,dashAttack)
        Buddy.aimSent = (Buddy.aimSent or 0) + 1
        if Buddy.aimSent <= 5 or Buddy.aimSent % 100 == 0 then
            NetLog("aim: my " .. t.name .. " at " .. math.floor(x) .. "," .. math.floor(y) ..
                " (" .. from .. ", " .. Buddy.aimSent .. ")")
        end
    end })

    NetLog("aim: my shots go to the partner with their aim point")
end

-- Приём только запоминает, играет насос (`Buddy.Attack`), в игровом потоке.
function Buddy.DecodeFireFrame(fx,fy,tx,ty,angle)
    local f={fx=tonumber(fx)/1000,fy=tonumber(fy)/1000,
        tx=tonumber(tx)/1000,ty=tonumber(ty)/1000,angle=tonumber(angle)/1000000}
    for key,value in pairs(f) do
        if value~=value or math.abs(value)>(key=="angle" and 1000 or 10000000) then return nil end
    end
    return f
end

function Buddy.OnAim(text)
    if Buddy.OnGunCritical(text) or Buddy.OnShieldReturn(text) or Buddy.OnAimRetry(text) or Buddy.OnProjectileLifecycle(text) then return true end
    local dashAttack
    local plain,dashSerial,dashMs=text:match("^(AM2? SwordWeaponDash .+) D(%d+) (%d+)$")
    if plain then
        if not Buddy.HasPeerFeature("SC3") then return true end
        dashSerial,dashMs=tonumber(dashSerial),tonumber(dashMs)
        if dashSerial<1 or dashSerial>9007199254740991 or dashMs>500 then return true end
        dashAttack={serial=dashSerial,milliseconds=dashMs}
        text=plain
    end
    local powerShot = text:match("^AM2? BowWeapon .+ P$") ~= nil
    if powerShot then
        if not Buddy.HasPeerFeature("BP1") then return true end
        text = text:sub(1, -3)
    end
    local weapon,room,x,y,version,serial,chargeTime,chargeRemaining,move,fx,fy,tx,ty,angle=string.match(text,"^AM2 (%S+) (%S+) (-?%d+) (-?%d+) (%d+) (%d+) (%d+) (%d+) (-?%d+) (-?%d+) (-?%d+) (-?%d+) (-?%d+) (-?%d+)$")
    if weapon==nil then weapon,room,x,y,version,serial,chargeTime,chargeRemaining,move=string.match(text,"^AM (%S+) (%S+) (-?%d+) (-?%d+) (%d+) (%d+) (%d+) (%d+) (-?%d+)$") end
    if weapon==nil then weapon,room,x,y,version,serial=string.match(text,"^AM (%S+) (%S+) (-?%d+) (-?%d+) (%d+) (%d+)$") end
    if weapon==nil then weapon,room,x,y,version=string.match(text,"^AM (%S+) (%S+) (-?%d+) (-?%d+) (%d+)$") end
    if weapon==nil then weapon,room,x,y=string.match(text,"^AM (%S+) (%S+) (-?%d+) (-?%d+)$") end
    if weapon == nil then
        return false
    end
    if powerShot and ((tonumber(chargeTime) or 0) <= 0 or tonumber(chargeRemaining) ~= 0) then return true end
    local frame=fx and Buddy.DecodeFireFrame(fx,fy,tx,ty,angle) or nil
    if fx and not frame then return true end
    if room == tostring(CurrentRoomName()) then
        serial=tonumber(serial)
        local actions=Buddy.IncomingActions()
        if serial and actions.seen[serial] then
            if actions.done[serial] then NetSend("AA "..serial.." "..room) end
            return true
        end
        if tonumber(x) == 0 and tonumber(y) == 0 then
            local peer = CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil
            local at = peer ~= nil and GetLocation({ Id = peer.ObjectId }) or nil
            local angle = peer ~= nil and GetAngle({ Id = peer.ObjectId }) or nil
            if at ~= nil and angle ~= nil then
                x = at.X + math.cos(math.rad(angle)) * Buddy.AIM_FALLBACK
                y = at.Y - math.sin(math.rad(angle)) * Buddy.AIM_FALLBACK
            end
        end
        Buddy.shots = Buddy.shots or {}
        if #Buddy.shots < 16 then
            Buddy.shots[#Buddy.shots + 1] = { weapon = weapon, x = tonumber(x), y = tonumber(y),version=tonumber(version),serial=serial,at=_worldTime or 0,chargeTime=chargeTime and tonumber(chargeTime)/1000000,chargeRemaining=chargeRemaining and tonumber(chargeRemaining)/1000000,move=move and tonumber(move)>=0 and tonumber(move)/10000 or nil,
                frame=frame, powerShot=powerShot, dashAttack=dashAttack }
            if serial then actions.seen[serial]=true if Buddy.GunCriticalActionAccepted then Buddy.GunCriticalActionAccepted(serial,weapon)end end
        end
    end
    return true
end

function Buddy.Shoot(id, shot)
    if not Buddy.NativeActionReady(shot) then return false end
    local weapon = shot.weapon
    if shot.frame then shot.x,shot.y=shot.frame.tx,shot.frame.ty end
    -- The owner already chose and fired this variant. Native input swaps on the
    -- copy would transfer its trigger/control to the next combo before replay.
    -- Each fired variant arrives explicitly; keep native projectiles/effects.
    Buddy.NoAimLine(id, weapon)

    -- Release the previous walking input before the fire animation starts.
    if shot.move == 0 and NetUnitInput then
        NetUnitInput(id, GetAngle({ Id = id }) or 0, 0, 0.016, true)
    end
    local target = SpawnObstacle({ Name = "InvisibleTarget", Group = "Scripting", LocationX = shot.x, LocationY = shot.y })
    -- AngleTowardTarget only requests a turn. A queued native shot can fire
    -- before that turn completes, especially just after the replica's dash.
    -- Commit its goal angle once for this shot, as the owner already aimed it.
    local at = GetLocation({ Id = id })
    if at ~= nil and type(at.X) == "number" then
        local dx, dy = shot.x - at.X, at.Y - shot.y
        if dx * dx + dy * dy > 0.01 then
            SetGoalAngle({ Id = id, Angle = math.deg(math.atan2(dy, dx)) % 360, CompleteAngle = true })
        end
    end

    -- Клип тела и дуга - как игра делает для ИИ (`EnemyAI.lua:2396-2408`).
    local swing = GetWeaponDataValue({ Id = id, WeaponName = weapon, Property = "FireGraphic" })
local animation
do
  local upgrade = WeaponUpgradeData and WeaponUpgradeData[Buddy.PartnerWeapon]
  local aspect = Buddy.partnerAspect
  local traitName = upgrade and aspect and upgrade[aspect] and upgrade[aspect].TraitName
  local trait = traitName and TraitData and TraitData[traitName]
  local changes = trait and trait.PropertyChanges
  if type(changes) == "table" then
    for _, change in ipairs(changes) do
      if type(change) == "table"
        and change.WeaponName == weapon
        and change.WeaponProperty == "FireGraphic"
        and type(change.ChangeValue) == "string"
        and change.ChangeValue ~= ""
        and change.ChangeValue ~= "null" then
        animation = change.ChangeValue
        break
      end
    end
    if type(animation) == "string" then
      swing = animation
    end
  end
end
    local arc = GetWeaponDataValue({ Id = id, WeaponName = weapon, Property = "FireFx" })
    if not shot.visualPlayed then
      shot.visualPlayed = true
      if type(swing) == "string" and swing ~= "null" then
        pcall(SetAnimation, { Name = swing, DestinationId = id })
      end
      if type(arc) == "string" and arc ~= "null" then
        pcall(CreateAnimation, { Name = arc, DestinationId = id })
      end
    end

    Buddy.BeginNativeAction(id,shot)
    local ok = Buddy.FireFromMirror({ Weapon = weapon, Id = id, DestinationId = target, AutoEquip = true, ReloadInstantly = true, CoopChargeTime = shot.chargeTime, CoopChargeRemaining = shot.chargeRemaining, CoopFireFrame=shot.frame, CoopBowPowerShot=shot.powerShot })
    if not ok then Buddy.CancelNativeAction(shot) end

    -- Заряжаемое оружие (лук, бросок) стреляет позже вызова - цель живёт до
    -- выстрела.
    thread(function()
        wait(Buddy.AIM_TARGET_LIFE)
        pcall(Destroy, { Id = target })
    end)

    if not ok then return false end
    Buddy.shotVisualUntil = (_worldTime or 0) + 0.6
    Buddy.aimPlayed = (Buddy.aimPlayed or 0) + 1
    if Buddy.aimPlayed <= 5 or Buddy.aimPlayed % 100 == 0 then
        NetLog(string.format("aim: the partner's %s at %d,%d played, ok=%s (%d)", weapon, shot.x, shot.y,
            tostring(ok), Buddy.aimPlayed))
    end
    return true
end

-- Дары напарника видны и на чужом экране.
--
-- Молнию Зевса и прочие «оружия по попаданию» игра запускает из Lua тем же
-- `FireWeaponFromUnit` от героя (`Powers.lua:141-146`, `CheckOnDamagedPowers`;
-- у Зевса `AddOnDamageWeapons = { "ChainLightning" }`, `TraitData.lua:769`).
-- На копии соседа этого вызова нет вовсе: урон его молнии приезжает числом
-- (`X`), а самой молнии нет. Замерено 27.09: хозяин с `ZeusWeaponTrait` бьёт
-- на 25 и 10, у второй над тем же врагом числа есть, молнии нет ни на одном
-- из восьми кадров серии. Каждый такой вызов от СВОЕГО героя уезжает соседу
-- (`O`), и тот повторяет его от зеркала тем же вызовом, что и сама игра. Урон
-- повтора не засчитывается (обёртка `Damage`): он уже пришёл числом.
Buddy.powerStats = { sent = 0, played = 0, stamp = 0, seen = {} }

-- Уезжает только то, что герою дали дары: списки, которые наполняют сами
-- дары (`AddOnDamageWeapons`, `AddOnFireWeapons` - `[оружие][дар]`,
-- `AddOnHitWeapons` - `[дар]`, `AddWallSlamWeapons` - список;
-- `UpgradeManager.lua:252-400`). Игра зовёт `FireWeaponFromUnit` от героя и
-- для ловушек комнаты: замерено, по сети уехал `RubbleFall` - обвал потолка
-- над героем, и у соседа он упал второй раз.
-- EffectType::WEAPON_FIRE is 8 in the supported engine. These effects
-- originate inside the engine, without a Lua FireWeaponFromUnit call. Their
-- actual fired events are authoritative; the copy must not start a second
-- instance automatically when its parent weapon is replayed.
function Buddy.IsNativePowerEffect(id,weapon,effect)
    if not id or not weapon or not effect or not GetEffectDataValue then return false end
    local ok,kind=pcall(GetEffectDataValue,{Id=id,WeaponName=weapon,EffectName=effect,Property="Type"})
    return ok and kind==8
end

-- This is called only for incoming boon records which activate an effect:
-- the owner therefore includes it in MyBoonEffects and relays its native hit
-- through E3. The copy keeps the projectile and its damage, but E3 applies
-- the vulnerability once. Explicit ApplyEffectFromWeapon ignores Active.
-- Self effects (deflection, invulnerability, charging) have no vulnerability
-- flag and keep their native activation. Base-active powers are untouched.
function Buddy.IsRelayedHitEffect(id,weapon,effect)
    if not id or not weapon or not effect or not GetEffectDataValue then return false end
    local ok,vulnerable=pcall(GetEffectDataValue,{Id=id,WeaponName=weapon,EffectName=effect,Property="IsVulnerabilityEffect"})
    return ok and vulnerable==true
end

-- A delayed live property update must keep the same effect authority as
-- the installed boon record. Without this, BU.Active=true arriving after EF
-- re-enables the automatic projectile effect which EF deliberately disabled.
-- Only an active record for this body, room, weapon and effect grants E3
-- authority; unrelated native/base-active effects keep their normal setter.
function Buddy.BoonRelaysHitEffect(id,weapon,effect)
    local state=Buddy.boonState
    if not state or state.id~=id or not CurrentRun or state.room~=CurrentRun.CurrentRoom then return false end
    if not Buddy.IsRelayedHitEffect(id,weapon,effect) then return false end
    for _,rec in ipairs(state.applied or {}) do
        local change=rec.change or {}
        if rec.weapon==weapon and change.EffectName==effect
            and change.EffectProperty=="Active" and change.ChangeValue==true then return true end
    end
    return false
end

function Buddy.NativePowerEffect(hero,weapon)
    if not hero then return false end
    Buddy.OutgoingActions()
    -- Native type is not proof that the hero still owns the granting trait.
    for _,trait in pairs(hero.Traits or {}) do
        for _,change in pairs(trait.PropertyChanges or {}) do
            if change.EffectName==weapon then
                if Buddy.IsNativePowerEffect(hero.ObjectId,change.WeaponName,weapon) then
                    Buddy.nativePowerKinds[weapon]=true return true
                end
                for _,parent in pairs(change.WeaponNames or {}) do
                    if Buddy.IsNativePowerEffect(hero.ObjectId,parent,weapon) then
                        Buddy.nativePowerKinds[weapon]=true return true
                    end
                end
            end
        end
    end
    return false
end

function Buddy.PowerIsRelayed(hero, weapon)
    if hero == nil or weapon == nil then
        return false
    end

    for _, list in pairs({ hero.OnDamageWeapons or {}, hero.OnFireWeapons or {} }) do
        if type(list) == "table" then
            for _, powers in pairs(list) do
                if type(powers) == "table" and powers[weapon] ~= nil then
                    return true
                end
            end
        end
    end

    if type(hero.OnHitWeapons) == "table" and hero.OnHitWeapons[weapon] ~= nil then
        return true
    end

    if type(hero.OnSlamWeapons) == "table" then
        for _, name in pairs(hero.OnSlamWeapons) do
            if name == weapon then
                return true
            end
        end
    end

    -- Спутник (левый курок): `DoAssist` стреляет оружием спутника от героя
    -- (`AssistScripts.lua:62-80`), списки выше его не содержат.
    -- У Ахиллеса и Патрокла - список оружий (`AchillesPatroclusAssist`,
    -- `AssistScripts.lua:153`).
    for _, assist in pairs(hero.AssistWeapons or {}) do
        if type(assist) == "table" and assist.WeaponName == weapon then
            return true
        end
        for _, name in pairs(type(assist) == "table" and assist.AssistWeapons or {}) do
            if name == weapon then
                return true
            end
        end
    end

    -- Призыв бога. Его оружие стреляет тем же `FireWeaponFromUnit` от героя
    -- (`ShoutScripts.lua:323-429`; молнии Зевса и Диониса - через
    -- `FireWeaponWithinRange`, `Powers.lua:821`), но ни в один список выше не
    -- входит: у соседа призыва не было видно вовсе. Оружие призыва - то, что
    -- дар с `AddShout` надевает заранее (`PreEquipWeapons`, у Артемиды
    -- `TraitData.lua:6764`), и `OnSuperWeapons` (`ShoutScripts.lua:162`).
    for _, trait in pairs(hero.Traits or {}) do
        local data = trait ~= nil and trait.Name ~= nil and TraitData ~= nil and TraitData[trait.Name] or nil
        if data ~= nil and (data.AddShout ~= nil or data.OnSuperWeapons ~= nil) then
            for _, name in pairs(data.PreEquipWeapons or {}) do
                if name == weapon then
                    return true
                end
            end
            for _, entry in pairs(data.OnSuperWeapons or {}) do
                if entry == weapon or (type(entry) == "table" and Contains ~= nil and Contains(entry, weapon)) then
                    return true
                end
            end
        end
    end

    if hero.OnDamagedWeapons ~= nil and hero.OnDamagedWeapons[weapon] ~= nil then return true end
    for _, trait in pairs(hero.Traits or {}) do
        for _, name in pairs(trait.PreEquipWeapons or {}) do if name == weapon then return true end end
        for _, name in pairs(trait.AmmoDropWeapons or {}) do if name == weapon then return true end end
        for _, data in pairs({ trait.StoredAmmoWaveWeapon or {} }) do
            if data.Name == weapon then return true end
        end
    end
    return false
end

function Buddy.InstallPowerRelay()
    if Buddy.realFire ~= nil or FireWeaponFromUnit == nil then
        return
    end

    Buddy.realFire = FireWeaponFromUnit

    FireWeaponFromUnit = function(args)
        -- Враг-зеркало у второй сам не стреляет: его выстрелы делает хозяин и
        -- присылает (`F`, `OnEnemyShotMessage`). ИИ зеркала и так не запущен,
        -- но игра стреляет от врага и мимо ИИ - в ответ на урон
        -- (`OnDamagedWeapons`, `EnemyData.lua:2515`). Замерено 28.09 на
        -- мини-боссе-разделителе: у второй 12 своих осколков (здоровье 23 - её
        -- собственное, у ключевых хозяйских 20) против 4 у хозяина - каждый её
        -- удар по зеркалу босса рождал осколки через `SpawnSplitterFragment`.
        if Role() == "client" and args ~= nil and args.Id ~= nil and enemyKey[args.Id] ~= nil
            and not enemyKeyStats.replayingShot then
            enemyKeyStats.ownShotSkipped = enemyKeyStats.ownShotSkipped or {}
            if not enemyKeyStats.ownShotSkipped[tostring(args.Weapon)] then
                enemyKeyStats.ownShotSkipped[tostring(args.Weapon)] = true
                NetLog("enemies: " .. tostring(args.Weapon) .. " from the mirror " .. tostring(enemyKey[args.Id]) ..
                    " is not fired here - the host fires it and sends the shot")
            end
            return nil
        end

        if args ~= nil and args.Id ~= nil and args.Weapon ~= nil and CurrentRun ~= nil then
            local mine = MyHero()

            if mine ~= nil and args.Id == mine.ObjectId
                and not Buddy.ShotIsMine(mine, args.Weapon)
                and not Contains((WeaponSets or {}).HeroRushWeapons or {}, args.Weapon)
                and not Buddy.ForeignHeroEvent() then
                Buddy.RememberPower(args,mine)
            end
        end
        return Buddy.realFire(args)
    end

    NetLog("powers: relay installed")
end

function Buddy.OnPower(text)
    local stamp, weapon, key, fromTarget, x, y, payload =
        string.match(text, "^O (%d+) (%S+) (%S+) ([01]) (-?%d+) (-?%d+) (%S+)$")
    if stamp == nil then stamp, weapon, key, fromTarget = string.match(text, "^O (%d+) (%S+) (%S+) ([01])$") end
    if stamp == nil then
        return false
    end

    local eventArgs = Buddy.UnpackArgs(payload)
    if eventArgs.CoopRoom ~= nil and eventArgs.CoopRoom ~= tostring(CurrentRoomName()) then return true end
    eventArgs.CoopRoom = nil

    local serial=eventArgs.CoopAction
    eventArgs.CoopAction=nil
    local stats=Buddy.powerStats
    local actions=Buddy.IncomingActions()
    if serial then
        if actions.seen[serial] then
            if actions.done[serial] then NetSend("AA "..serial.." "..tostring(CurrentRoomName())) end
            return true
        end
        actions.seen[serial]=true
    else
        if stats.seen[stamp] then return true end
        stats.seen[stamp]=true
    end

    Buddy.powerQueue=Buddy.powerQueue or {}
    Buddy.powerQueue[#Buddy.powerQueue+1]={weapon=weapon,key=key,fromTarget=fromTarget,x=x,y=y,args=eventArgs,serial=serial,room=tostring(CurrentRoomName()),at=_worldTime or 0}
    return true
end

function Buddy.PlayPower(event)
    local weapon,key,fromTarget,x,y,eventArgs=event.weapon,event.key,event.fromTarget,event.x,event.y,event.args
    local stats=Buddy.powerStats
    local partner=Buddy.ActionReady(event)
    if not partner or not Buddy.NativeActionReady(event) then return false end
    local dest = partner.ObjectId
    local bomb, bombKey, stale, bombRecord = Buddy.GunBombPowerTarget(key,eventArgs,weapon)
    if stale then
        if event.serial then Buddy.IncomingActions().done[event.serial]=true NetSend("AA "..event.serial.." "..tostring(CurrentRoomName())) end
        return true
    elseif bombKey then
        if not bomb then return false end
        dest=bomb.ObjectId
    elseif key ~= "-" then
        local enemy = enemyByKey[key]
        if enemy and enemy.ObjectId and IsPlaced(enemy.ObjectId) then dest=enemy.ObjectId
        elseif x then key="-"
        else return false end
    end

    -- Призыв Артемиды рисует линию прицела - у зеркала она роняет игру.
    Buddy.NoAimLine(partner.ObjectId, weapon)

    local temporary = nil
    if key == "-" and x ~= nil then
        temporary = SpawnObstacle({ Name = "InvisibleTarget", Group = "Scripting",
            LocationX = tonumber(x), LocationY = tonumber(y) })
        dest = temporary
    end
    local args = ShallowCopyTable(eventArgs)
    args.CoopBoons=nil
    args.CoopBombToken,args.CoopBombScope=nil,nil
    args.Weapon, args.AutoEquip, args.Id, args.DestinationId = weapon, true, partner.ObjectId, dest
    args.FireFromTarget = fromTarget == "1"
    Buddy.BeginNativeAction(partner.ObjectId,event)
    local ok, err = Buddy.FireFromMirror(args)
    if not ok then Buddy.CancelNativeAction(event) end
    if temporary ~= nil then thread(function() wait(Buddy.AIM_TARGET_LIFE) pcall(Destroy, { Id = temporary }) end) end

    if not ok then return Buddy.RetryAction(event) end
    if bombRecord and weapon=="GunBombWeapon" then
        bombRecord.blastSerial,bombRecord.deadAt=event.serial,bombRecord.deadAt or (_worldTime or 0)
        bombRecord.terminal=true
    end

    stats.played = stats.played + 1
    if stats.played <= 5 or stats.played % 25 == 0 or not ok then
        NetLog("powers: the partner's " .. weapon .. " at " .. key .. " played from " ..
            tostring(partner.ObjectId) .. " ok=" .. tostring(ok) .. " " .. tostring(err) .. " (" .. stats.played .. ")")
    end

    return true
end

-- Эффекты даров на врагах - пересылкой, как урон.
--
-- Выстрелы зеркала - только вид: замерено 28.09 у хозяина, за 30 с боя с
-- Тесеем зеркало второй стреляло ~125 раз, а вызовов `Damage` с ним атакующим -
-- ноль. Поэтому эффект, который снаряд второй кладёт на её копию врага, до
-- врага хозяина не доходил никак (и наоборот): снимки SNAP, 158 пар - проклятие
-- второй только у неё, похмелье хозяина только у него.
--
-- Владелец видит наложение игровым событием `OnEffectApply`
-- (`Combat.lua:3466`). Источника в нём нет (замерено: поля `EffectName`,
-- `Stacks`, `Duration`, `Modifier`, `TriggeredByTable`, `triggeredById`...),
-- поэтому своим считается эффект, который мои дары включают на моём оружии
-- (`Buddy.MyBoonEffects` из `Buddy.SendBoons`). Сосед кладёт его игровым
-- `ApplyEffectFromWeapon` от зеркала: сила берётся с оружия зеркала (её
-- выставил `EF`), а урон проклятий с источником-зеркалом гасит обёртка
-- `Damage` - он и так приходит числом от владельца (`X`). Замерено: тики
-- похмелья идут в `Damage` с `AttackerId` источника и `EffectName` эффекта.
Buddy.effectEcho = {}
Buddy.effectQueue = {}
Buddy.effectStats = { sent = 0, put = 0 }

function Buddy.InstallEffectRelay()
    if Buddy.effectHooked or OnEffectApply == nil then
        return
    end
    Buddy.effectHooked = true

    OnEffectApply{
        function(triggerArgs)
            local victim = triggerArgs ~= nil and triggerArgs.TriggeredByTable or nil
            if victim == nil or victim.ObjectId == nil or CurrentRun == nil or victim == CurrentRun.Hero then
                return
            end

            local key = enemyKey[victim.ObjectId]
            local effect = triggerArgs.EffectName
            local weapon = effect ~= nil and Buddy.MyBoonEffects ~= nil and Buddy.MyBoonEffects[effect] or nil
            if key == nil or weapon == nil then
                return
            end

            -- Своё эхо: этот эффект только что положили мы по вести соседа.
            local echo = tostring(victim.ObjectId) .. "/" .. effect
            local till = Buddy.effectEcho[echo]
            if till ~= nil and (_worldTime or 0) <= till then
                Buddy.effectEcho[echo] = nil
                return
            end

            -- Echo is consumed first: leaving its marker behind would
            -- suppress a subsequent real hit by this player on the same unit.
            local spawnedProjectile
            if NetEffectOrigin then
                local source,actual,projectile=NetEffectOrigin(victim.ObjectId,effect)
                if source~=nil then
                    local own=MyHero()
                    if not own or source~=own.ObjectId then return end
                    if type(actual)=="string" and actual~="" then
                        -- Environmental weapons can report the hero as their
                        -- owner too. They already execute in each world.
                        if not Buddy.ShotIsMine(own,actual)
                            and not Contains((WeaponSets or {}).HeroRushWeapons or {},actual)
                            and not Buddy.PowerIsRelayed(own,actual)
                            and not Buddy.NativePowerEffect(own,actual)
                            and not Buddy.IsOwnedAmmoSlow(own,actual) then return end
                        weapon=actual
                        spawnedProjectile=projectile
                    end
                end
            end

            local stats = Buddy.effectStats
            stats.sent = stats.sent + 1
            Buddy.TellEffect(key,effect,weapon,nil,spawnedProjectile)
            if stats.sent <= 5 or stats.sent % 50 == 0 then
                NetLog("effects: my " .. effect .. " on " .. key .. " told the partner (" .. stats.sent .. ")")
            end
        end
    }

    NetLog("effects: relay of boon effects installed")
end

function Buddy.TellEffect(key,effect,weapon,clear,projectile)
    if not clear then Buddy.SendBoons() end
    Buddy.effectSerial=(Buddy.effectSerial or 0)+1
    NetSend((projectile and "E4 " or "E3 ")..Buddy.effectSerial.." "..Buddy.EffectScope().." "..(clear and "R" or "A")
        .." "..key.." "..effect.." "..(weapon or "-").." "..(clear and 0 or Buddy.boonVersion or 0)
        ..(projectile and (" "..projectile) or ""))
end

function Buddy.OnEffectMessage(text)
    local serial,scope,action,key,effect,weapon,version,projectile=string.match(text,"^E4 (%d+) (%S+) ([AR]) (%S+) (%S+) (%S+) (%d+) (%S+)$")
    if not serial then serial,scope,action,key,effect,weapon,version=string.match(text,"^E3 (%d+) (%S+) ([AR]) (%S+) (%S+) (%S+) (%d+)$") end
    if serial then
        if scope~=Buddy.EffectScope() then return true end
        local event={serial=tonumber(serial),scope=scope,key=key,effect=effect,weapon=weapon,
            clear=action=="R",projectile=projectile,version=tonumber(version),room=tostring(CurrentRoomName()),
            context=CurrentRun.CurrentRoom,at=_worldTime or 0}
        Buddy.effectSeen=Buddy.effectSeen or {}
        local seen=scope.."/"..serial
        if Buddy.effectSeen[seen] then return true end
        Buddy.effectSeen[seen]=true
        Buddy.EffectOrder(event,true)
        Buddy.effectQueue[#Buddy.effectQueue+1]=event
        return true
    end
    local serial,room,key,effect,weapon,version=string.match(text,"^E2 (%d+) (%S+) (%S+) (%S+) (%S+) (%d+)$")
    if serial then
        if room~=tostring(CurrentRoomName()) then return true end
        Buddy.effectSeen=Buddy.effectSeen or {}
        local seen=room.."/"..serial
        if Buddy.effectSeen[seen] then return true end
        Buddy.effectSeen[seen]=true
    else key,effect,weapon=string.match(text,"^EA (%S+) (%S+) (%S+)$") end
    if key == nil then
        return false
    end

    Buddy.effectQueue[#Buddy.effectQueue + 1] = { key = key, effect = effect, weapon = weapon,room=room or tostring(CurrentRoomName()),version=tonumber(version),at=_worldTime or 0 }
    return true
end

-- Apply and removal share one owner serial. Tombstones are received before
-- deferred native application, so a late apply cannot resurrect a clear.
function Buddy.EffectOrder(event,receive)
    if not CurrentRun or not CurrentRun.CurrentRoom then return false end
    if Buddy.effectOrderRoom~=CurrentRun.CurrentRoom then
        Buddy.effectOrderRoom=CurrentRun.CurrentRoom
        Buddy.effectCleared={} Buddy.effectApplied={}
    end
    if event.context and event.context~=CurrentRun.CurrentRoom then return false end
    if event.scope and event.scope~=Buddy.EffectScope() then return false end
    if not event.serial then return true end
    local key=event.key.."/"..event.effect
    if receive and event.clear then
        Buddy.effectCleared[key]=math.max(Buddy.effectCleared[key] or -1,event.serial)
    end
    if event.clear then return (Buddy.effectApplied[key] or -1)<=event.serial end
    return (Buddy.effectCleared[key] or -1)<event.serial
end

-- Кладётся в игровом потоке: в потоке приёма работа с игрой вешает Lua.
function Buddy.StopSelfEffect(hero, effect)
    local state = Buddy.selfVisuals ~= nil and Buddy.selfVisuals[effect] or nil
    if state == nil then return true end
    Buddy.selfVisuals[effect] = nil
    for _, name in ipairs(state.names) do
        pcall(StopAnimation, { Name = name, DestinationId = hero.ObjectId, CoopNetEcho = true })
    end
    return true
end

function Buddy.PlaySelfEffect(hero, effect, weapon)
    Buddy.selfVisuals = Buddy.selfVisuals or {}
    Buddy.StopSelfEffect(hero, effect)
    local names = {}
    for _, prop in ipairs({ "FrontFx", "BackFx" }) do
        local ok, name = pcall(GetEffectDataValue, { Id = hero.ObjectId, WeaponName = weapon,
            EffectName = effect, Property = prop })
        if ok and type(name) == "string" and name ~= "null" and name ~= "" then
            pcall(CreateAnimation, { Name = name, DestinationId = hero.ObjectId, CoopNetEcho = true })
            names[#names + 1] = name
        end
    end
    local state = { names = names, id = hero.ObjectId }
    Buddy.selfVisuals[effect] = state
    local ok, duration = pcall(GetEffectDataValue, { Id = hero.ObjectId, WeaponName = weapon,
        EffectName = effect, Property = "Duration" })
    if ok and type(duration) == "number" and duration > 0 then
        thread(function()
            wait(duration)
            if Buddy.selfVisuals[effect] == state and IsPlaced(hero.ObjectId) then Buddy.StopSelfEffect(hero, effect) end
        end)
    end
    NetLog("effects: self " .. effect .. " visuals=" .. #names)
    return true
end

function Buddy.PumpCombatQueues()
    Buddy.PumpPeerFeatures()
    for _,name in ipairs({"propertyQueue","powerQueue"}) do
        local queue=Buddy[name] or {}
        Buddy[name]={}
        if name=="propertyQueue" then table.sort(queue,function(a,b) return (a.serial or 0)<(b.serial or 0) end) end
        for _,event in ipairs(queue) do
            if event.room==tostring(CurrentRoomName()) then
                local played
                if name=="propertyQueue" then played=Buddy.PlayProperty(event) else played=Buddy.PlayPower(event) end
                if not played then
                    if (_worldTime or 0)-event.at<2 then Buddy[name][#Buddy[name]+1]=event
                    elseif event.serial then Buddy.IncomingActions().seen[event.serial]=nil end
                end
            end
        end
    end
end

function Buddy.PlayEffect(event)
    if event.done or not Buddy.EffectOrder(event) then return true end
    if event.room and event.room~=tostring(CurrentRoomName()) then return true end
    if event.running then return false end
    local buddy=Buddy.ActionReady(event,event.clear)
    if not buddy then return false end
    local enemy=event.key=="@" and buddy or enemyByKey[event.key]
    if not enemy or not enemy.ObjectId or not IsPlaced(enemy.ObjectId) then return false end
    if enemy.IsDead then return true end
    if event.clear or event.key=="@" then
        local ok,result
        if event.key=="@" then
            if event.clear then
                -- Native self-cast weapons also create real effects on the mirror.
                -- Removing only manually relayed visuals leaves their native buffs alive.
                ok,result=CoopNetProtectedCall("self-effect-clear",ClearEffect,
                    {Id=buddy.ObjectId,Name=event.effect,CoopNetEcho=true})
                if ok then
                    ok,result=CoopNetProtectedCall("self-effect-replay",Buddy.StopSelfEffect,buddy,event.effect)
                end
            else
                ok,result=CoopNetProtectedCall("self-effect-replay",Buddy.PlaySelfEffect,buddy,event.effect,event.weapon)
            end
        else
            ok,result=CoopNetProtectedCall("effect-clear",ClearEffect,
                {Id=enemy.ObjectId,Name=event.effect,CoopNetEcho=true})
        end
        if not ok then return false end
        event.done=true
        if not event.clear and event.serial then
            local key=event.key.."/"..event.effect
            Buddy.effectApplied[key]=math.max(Buddy.effectApplied[key] or -1,event.serial)
        end
        return true
    end

    -- Native application can dispatch yielding Lua callbacks. Recheck the same
    -- readiness/lifetime inside the real game coroutine, not only at scheduling.
    event.running=true
    thread(function()
        wait(0.001)
        if not Buddy.EffectOrder(event) or enemy.IsDead then
            event.done=true event.running=nil return
        end
        local owner=Buddy.ActionReady(event)
        if owner~=buddy or not IsPlaced(enemy.ObjectId) then event.running=nil return end
        local mark=tostring(enemy.ObjectId).."/"..event.effect
        Buddy.remoteEffectEcho=Buddy.remoteEffectEcho or {}
        Buddy.remoteEffectEcho[mark]=(_worldTime or 0)+0.5
        Buddy.effectEcho[mark]=(_worldTime or 0)+0.5
        local ok,result
        if Buddy.IsAmmoSlowPair(event.weapon,event.effect) then
            if NetApplyAmmoSlow then
                ok,result=CoopNetProtectedCall("ammo-meta-apply",NetApplyAmmoSlow,buddy.ObjectId,enemy.ObjectId,event.effect)
            else ok,result=true,false end
        elseif event.projectile then
            if NetApplySpawnedEffect then
                ok,result=CoopNetProtectedCall("spawned-effect-apply",NetApplySpawnedEffect,
                    buddy.ObjectId,enemy.ObjectId,event.weapon,event.effect,event.projectile)
            else ok,result=true,false end
        else
            ok,result=CoopNetProtectedCall("effect-apply",ApplyEffectFromWeapon,
                {Id=buddy.ObjectId,DestinationId=enemy.ObjectId,WeaponName=event.weapon,
                    EffectName=event.effect,AutoEquip=true,CoopNetEcho=true})
        end
        event.running=nil
        if not ok or result==false then
            Buddy.remoteEffectEcho[mark]=nil Buddy.effectEcho[mark]=nil
            Buddy.RetryAction(event)
            return
        end
        event.done=true
        if event.serial then
            local key=event.key.."/"..event.effect
            Buddy.effectApplied[key]=math.max(Buddy.effectApplied[key] or -1,event.serial)
        end
        Buddy.effectStats.put=Buddy.effectStats.put+1
        if Buddy.effectStats.put<=5 or Buddy.effectStats.put%50==0 then
            NetLog("effects: native applied "..event.effect.." on "..event.key.." ("..Buddy.effectStats.put..")")
        end
    end)
    return event.done==true
end

function Buddy.PumpEffects()
    if not CurrentRun or not CurrentRun.CurrentRoom then return end
    local queue=Buddy.effectQueue
    if #queue==0 then return end
    Buddy.effectQueue={}
    for _,event in ipairs(queue) do
        if not Buddy.PlayEffect(event) and (_worldTime or 0)-(event.at or 0)<2 then
            Buddy.effectQueue[#Buddy.effectQueue+1]=event
        end
    end
end

-- Спутник-юнит второй (Скелет, Медуза) рождается у хозяина - у её тела.
--
-- Эти спутники не стреляют оружием героя, а рождают юнит: `SkellyAssist` -
-- приманку `TrainingMeleeSummon`, на которую игра наводит врагов
-- (`TauntTargetId`), `DusaAssist` - союзницу `DusaSummon` (`AlwaysTraitor`),
-- `AssistScripts.lua:173-206`. Юниты мира живут у хозяина: Скелет хозяина уже
-- приходит второй ключом (замерено 28.09 11:40, `A_Combat10/TrainingMeleeSummon/1`
-- у обеих). А юнит второй рождался только у неё: у хозяина его не было, враги
-- хозяина его не видели, урон Медузы до них не доходил (вторая шлёт только
-- удары своего героя). Теперь вторая просит (`AU`), хозяин рождает тот же юнит
-- так же, как игра, но у тела второй; к ней он приходит ключом.
Buddy.ASSIST_UNITS = { SkellyAssist = "TrainingMeleeSummon", DusaAssist = "DusaSummon" }

function Buddy.InstallAssistUnits()
    if Buddy.assistHooked then
        return
    end
    Buddy.assistHooked = true

    for name in pairs(Buddy.ASSIST_UNITS) do
        local real = _G[name]
        if real ~= nil then
            _ENV[name] = function(assistData, ...)
                if Role() == "client" then
                    local duration = type(assistData) == "table" and tonumber(assistData.Duration) or 0
                    NetSend(string.format("AU %s %d", name, math.floor((duration or 0) * 1000)))
                    NetLog("assist: " .. name .. " - the host raises it at my body")
                    return
                end
                return real(assistData, ...)
            end
        end
    end

    NetLog("assist: the partner's unit companions live on the host")
end

-- Конец рывка-оружия (волна Посейдона, натиск Ареса) - пересылкой.
--
-- Призыв напарника играется на его зеркале (`Buddy.OnPower`), и игровой
-- обработчик `OnWeaponFired "PoseidonSurfWeapon AresSurgeWeapon"`
-- (`ShoutScripts.lua:440`) стрелявшего не проверяет: выключает `Use` и ставит
-- `SurgeActive` НАШЕМУ герою, а вернуть их должен `OnRamWeaponComplete`. У
-- зеркала он не приходит (опыт 28.09 18:15: `SURFFIRED owner=1000004`, 8 с
-- `SurgeActive=true`), и хозяин до конца забега не мог поднять дар. Рывок
-- кончается у владельца - его игра и говорит когда; мы кончаем рывок зеркала
-- тем, чем игра кончает свой (`EndRamWeapons`, `ShoutScripts.lua:433`), и
-- игровой же обработчик конца возвращает герою управление.
function Buddy.InstallRamRelay()
    if Buddy.ramHooked or OnRamWeaponComplete == nil then
        return
    end
    Buddy.ramHooked = true

    OnRamWeaponComplete({
        function(triggerArgs)
            local mine = MyHero()
            local owner = triggerArgs ~= nil and triggerArgs.OwnerTable or nil
            if mine ~= nil and owner ~= nil and owner.ObjectId == mine.ObjectId then
                NetSend("RC " .. tostring(triggerArgs.name))
            end
        end
    })

    NetLog("rams: my ram weapons end on the partner's mirror too")
end

function Buddy.EndMirrorRam(why)
    local id = Buddy.Id
    if id ~= nil and IsPlaced(id) and EndRamWeapons ~= nil then
        pcall(EndRamWeapons, { Id = id })
        NetLog("rams: ended the ram of the mirror " .. tostring(id) .. " (" .. tostring(why) .. ")")
    end
end

-- Перед снятием зеркала: его рывок кончен, его снаряды погашены.
--
-- Снаряд, долетевший после снятия зеркала, приходит в игровой обработчик
-- попадания без атакующего - `Combat.lua:2848` (`attacker.ObjectId`, падение
-- 36, 28.09 12:56:58). Своего героя игра не снимает, пока летят его снаряды;
-- гасит их она тем же `ExpireProjectiles` (`CombatPresentation.lua:3107`).
-- Гаснут ВСЕ, без игрового списка исключений: в нём как раз долгие снаряды
-- героя - лоб Диониса, граната ружья (`ExpireProjectileExcludeProjectileNames`,
-- `WeaponSets.lua:174`). И гаснут ДО снятия, с паузой: смерть снаряда игра
-- разбирает не в тот же миг (`OnProjectileDeath`, `Combat.lua:2807`), и
-- погашенный вплотную к `Destroy` снаряд броска приходил уже без атакующего -
-- 29.09 23:40:22 у хозяина, то же падение 36, в одной миллисекунде со снятием.
-- При уходе из комнаты боя уже нет, а смена карты гасит всё и так.
Buddy.EXPIRE_WAIT = 0.15

function Buddy.BeforeTakeOut(why)
    Buddy.EndMirrorRam(why)
    outlined.Remove(why)
    if ExpireProjectiles ~= nil and Buddy.Id ~= nil then
        pcall(ExpireProjectiles, {})
        wait(Buddy.EXPIRE_WAIT)
    end
end

function Buddy.OnRamComplete(text)
    local name = string.match(text, "^RC (%S+)$")
    if name == nil then
        return false
    end
    Buddy.EndMirrorRam(name .. " ended at the partner")
    return true
end

function Buddy.OnAssistUnit(text)
    local name, ms = string.match(text, "^AU (%S+) (%d+)$")
    if name == nil then
        return false
    end

    if Role() == "host" then
        Buddy.assistQueue = Buddy.assistQueue or {}
        Buddy.assistQueue[#Buddy.assistQueue + 1] = { name = name, duration = (tonumber(ms) or 0) / 1000 }
    end
    return true
end

function Buddy.PumpAssistUnits()
    local queue = Buddy.assistQueue
    if queue == nil or #queue == 0 then
        return
    end
    Buddy.assistQueue = {}

    local buddy = CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil
    if buddy == nil or buddy.ObjectId == nil or not IsPlaced(buddy.ObjectId) then
        return
    end

    for _, want in ipairs(queue) do
        local unitName = Buddy.ASSIST_UNITS[want.name]
        local data = unitName ~= nil and EnemyData ~= nil and EnemyData[unitName] or nil
        if data ~= nil then
            local unit = DeepCopyTable(data)
            unit.BlocksLootInteraction = false
Buddy.LoadAssist(unitName)
            unit.ObjectId = SpawnUnit({ Name = data.Name, Group = "Standing", DestinationId = buddy.ObjectId,
                OffsetX = 0, OffsetY = 0 })
            SetupEnemyObject(unit, CurrentRun)

            if want.name == "SkellyAssist" then
                CurrentRun.CurrentRoom.TauntTargetId = unit.ObjectId
            else
                CurrentRun.CurrentRoom.DestroyAssistUnitOnEncounterEndId = unit.ObjectId
                CurrentRun.CurrentRoom.DestroyAssistProjectilesOnEncounterEnd = "DusaFreezeShotNonHoming"
                thread(EndDusaAssist, unit, { Duration = want.duration })
            end

            NetLog("assist: raised the partner's " .. unitName .. " as " .. tostring(unit.ObjectId) ..
                " at her body " .. tostring(buddy.ObjectId))
        end
    end
end

-- Выстрел ВРАГА уезжает второй копии отдельным сообщением.
--
-- Заказчик: «анимации врага рваные, эффектов врага нет». И не могло их быть:
-- зеркалу мы ставили только клип тела, а снаряд, вспышка, звук и разлёт живут в
-- оружии - их запускает движковый `FireWeaponFromUnit` (`EnemyAI.lua:2408`),
-- которого у зеркала никто не звал: его ИИ погашен. Клип без оружия и выглядит
-- рвано - замах есть, выстрела нет.
--
-- Разведка по исходникам показала, что этот вызов - нативный и снаружи AI-потока
-- работает: кулдауны и проверки лежат в Lua-обёртке `AttackerFireWeapon`, а не
-- внутри него. Значит вторая копия может проиграть выстрел ровно тем же путём,
-- что и сама игра, и получить снаряд с эффектами даром.
-- Счётчики выстрелов - одной таблицей: предел Lua 200 локальных на файл.
local shotStats = { sent = 0, played = 0 }
local enemyShotRelayHooked = false
local enemyShotStamp = 0
local enemyShotSeen = {}
local enemyShotMarker = nil
local enemyVolleyAt = {}
local enemyVolleySkipped = 0

-- Секунд, в течение которых выстрелы одного врага одним оружием считаются одним
-- залпом. Полсекунды: замерено, что залп из трёх идёт заметно быстрее.
local ENEMY_VOLLEY = 0.5

function enemyKeyStats.IsRepeatedVolley(owner,key,weapon,volley,now)
    local room=CurrentRun and CurrentRun.CurrentRoom
    if enemyKeyStats.volleyRoom~=room then
        enemyVolleyAt={} enemyKeyStats.volleyRoom=room
    end
    local name=key.."/"..tostring(weapon)
    local previous=enemyVolleyAt[name]
    local native=type(volley)=="number" and volley>=0 and volley==math.floor(volley)
    local duplicate=false
    if previous and previous.owner==owner then
        if native then duplicate=previous.volley==volley
        else duplicate=now>=previous.at and now-previous.at<ENEMY_VOLLEY end
    end
    if not duplicate then enemyVolleyAt[name]={owner=owner,volley=native and volley or nil,at=now} end
    return duplicate
end


-- Общая нумерация игроков: 1 - герой хозяина, 2 - герой второй копии.
--
-- Таблица `slotOf`, лежавшая тут с прежних времён, НИКОГДА не заполнялась: в
-- логе каждый выстрел уходил как `at slot 0`, и вторая копия наводила его на
-- своего игрока вместо того, кого бьют на самом деле. Нумерацию считаем от
-- ролей: «свой» на хосте - первый, на клиенте - второй.
local function SlotOfBody(id)
    if id == nil or CurrentRun == nil then
        return 0
    end

    local mine = MyHero()
    local partner = rawget(CurrentRun, "Hero2")
    local mineSlot = Role() == "host" and 1 or 2

    if mine ~= nil and mine.ObjectId == id then
        return mineSlot
    end

    if partner ~= nil and partner.ObjectId == id then
        return 3 - mineSlot
    end

    return 0
end

local function BodyBySlot(slot)
    if CurrentRun == nil or slot == nil or slot < 1 then
        return nil
    end

    local mine = MyHero()
    local partner = rawget(CurrentRun, "Hero2")
    local mineSlot = Role() == "host" and 1 or 2

    if slot == mineSlot then
        return mine ~= nil and mine.ObjectId or nil
    end

    return partner ~= nil and partner.ObjectId or nil
end

-- An InvisibleTarget supplies the endpoint but does not turn the native NPC.
-- Capture the real source facing, including zero; never infer it from a hero.
function enemyKeyStats.PackEnemyShot(stamp,key,weapon,aim,origin,owner)
    local prefix=string.format("%d %s %s %d %d %d %d",stamp,key,weapon,
        math.floor(aim.X),math.floor(aim.Y),math.floor(origin.X),math.floor(origin.Y))
    if type(GetAngle)=="function" and type(IsPlaced)=="function" and IsPlaced(owner) then
        local ok,angle=pcall(GetAngle,{Id=owner})
        if ok and type(angle)=="number" and angle==angle and math.abs(angle)<=360000 then
            local facing=math.floor((angle%360)*1000+.5)%360000
            return "F2 "..prefix.." "..facing
        end
    end
    return "F "..prefix
end

function enemyKeyStats.DecodeEnemyShot(text)
    local stamp,key,weapon,ax,ay,ox,oy,facing=string.match(text,
        "^F2 (%d+) (%S+) (%S+) (-?%d+) (-?%d+) (-?%d+) (-?%d+) (%d+)$")
    if stamp then
        facing=tonumber(facing)
        if not facing or facing<0 or facing>=360000 then return nil end
        for _,value in ipairs({ax,ay,ox,oy}) do
            local number=tonumber(value)
            if not number or math.abs(number)>10000000 then return nil end
        end
        return stamp,key,weapon,ax,ay,ox,oy,facing/1000
    end
    if text:sub(1,3)=="F2 " then return nil end
    stamp,key,weapon,ax,ay,ox,oy=string.match(text,"^F (%d+) (%S+) (%S+) (-?%d+) (-?%d+) (-?%d+) (-?%d+)$")
    if stamp==nil then stamp,key,weapon,ax,ay=string.match(text,"^F (%d+) (%S+) (%S+) (-?%d+) (-?%d+)$") end
    return stamp,key,weapon,ax,ay,ox,oy
end

function enemyKeyStats.ApplyEnemyShotFacing(enemy,facing)
    if facing==nil then return end
    local mine=MyHero()
    if not enemy or not enemy.ObjectId or (mine and enemy.ObjectId==mine.ObjectId) or enemy.ObjectId==Buddy.Id then return end
    if type(SetAngle)=="function" then
        pcall(SetAngle,{Id=enemy.ObjectId,Angle=facing,Duration=0,CoopNetEcho=true})
    end
    if type(SetGoalAngle)=="function" then
        pcall(SetGoalAngle,{Id=enemy.ObjectId,Angle=facing,CompleteAngle=true,Duration=0,CoopNetEcho=true})
    end
end

local function InstallEnemyShotRelay()
    if enemyShotRelayHooked or OnWeaponFired == nil then
        return
    end

    enemyShotRelayHooked = true

    -- Поле 8 цели: сколько снарядов врагов сейчас летит.
    --
    -- Отдельного счётчика у игры нет: в движке есть `ExpireProjectiles`,
    -- `GetProjectileProperty` и событие `OnProjectileDeath`, но списка живых
    -- снарядов Lua не видит (проверено по строкам `EngineWin64s.dll`). Поэтому
    -- считаем сами по двум событиям игры: `OnWeaponFired` даёт ОДНО событие на
    -- КАЖДЫЙ снаряд залпа (замерено раньше, отсюда и склейка залпов ниже), а
    -- `OnProjectileDeath` (`Combat.lua:2807`) - одно на каждый погибший.
    -- Считаем по имени оружия, чтобы приход и уход шли парами.
    OnProjectileDeath({
        function(triggerArgs)
            if triggerArgs == nil or triggerArgs.WeaponName == nil then
                return
            end

            Buddy.ProjectileDied(triggerArgs)
            local left = enemyKeyStats.flying[triggerArgs.WeaponName]

            if left ~= nil and left > 0 then
                enemyKeyStats.flying[triggerArgs.WeaponName] = left - 1
            end
        end
    })

    OnWeaponFired({
        function(triggerArgs)
            if CurrentRun == nil or triggerArgs == nil then
                return
            end

            local owner = triggerArgs.OwnerTable
            if owner == nil or owner.ObjectId == nil or triggerArgs.name == nil then
                return
            end

            local key = enemyKey[owner.ObjectId]
            if key == nil then
                return
            end

            -- Счёт ведут ОБЕ копии: у второй те же выстрелы играет наш повтор
            -- через `FireWeaponFromUnit`, и он поднимает то же событие игры.
            enemyKeyStats.flying[triggerArgs.name] =
                (enemyKeyStats.flying[triggerArgs.name] or 0) + 1

            if Role() ~= "host" then
                return
            end

            -- Цель важна: снаряд летит в того, в кого целился хозяин.
            --
            -- В самом событии её нет - замерено, в логе стояло `at slot 0` на
            -- каждом выстреле, то есть `DestinationId` приходит пустым, и вторая
            -- копия наводила удар на своего игрока, а не на того, кого бьют.
            -- Поэтому цель берём у самого врага, а если и там пусто - по
            -- ближайшему телу: так её выбирает и штатный ИИ.
            local target = triggerArgs.DestinationId or owner.AITargetId or owner.TargetId
            local targetSlot = SlotOfBody(target)

            if targetSlot == 0 then
                -- Цели в событии нет - берём ближайшее тело, как это делает и
                -- сам ИИ (`EnemyAI.lua` выбирает ближайшего героя).
                local at = GetLocation({ Id = owner.ObjectId })
                local best = nil

                if at ~= nil and type(at.X) == "number" then
                    for slot = 1, 2 do
                        local id = BodyBySlot(slot)
                        local body = id ~= nil and GetLocation({ Id = id }) or nil

                        if body ~= nil and type(body.X) == "number" then
                            local d = (body.X - at.X) ^ 2 + (body.Y - at.Y) ^ 2
                            if best == nil or d < best then
                                best = d
                                targetSlot = slot
                            end
                        end
                    end
                end
            end

            -- Номер выстрела и ТОЧКА, куда он летит.
            --
            -- Заказчик: «снарядов несколько летит от врагов, хотя в оригинале
            -- он один» и «не совпадает периодически направление снарядов».
            -- Обе беды от одного пакета: он ехал без номера и без точки.
            --
            -- Без номера повтор UDP (а они приходят и по два раза - для урона
            -- дедупликация давно есть) рождает ВТОРОЙ снаряд из того же
            -- выстрела. Без точки вторая копия наводит выстрел на своё тело
            -- игрока, а тело у неё стоит не там, где оно стояло у хозяина в миг
            -- выстрела: отсюда разные направления.
            --
            -- Теперь едет и номер, и место цели в момент выстрела - стрелять
            -- будем в неподвижную метку, а не в живое тело.
            local captured,aimKind=Buddy.EnemyFireAim(owner,triggerArgs.name,triggerArgs.Volley)
            local aim=captured or (target~=nil and GetLocation({Id=target}) or nil)

            if aim == nil or type(aim.X) ~= "number" then
                local id = BodyBySlot(targetSlot)
                aim = id ~= nil and GetLocation({ Id = id }) or nil
            end

            if aim == nil or type(aim.X) ~= "number" then
                return
            end

            -- Один пакет на ЗАЛП, а не на каждый выстрел в нём.
            --
            -- Заказчик: «на одном экране стреляют три врага, а у хоста стреляет
            -- один враг тремя снарядами». Так и было: залп из трёх даёт три
            -- события `OnWeaponFired`, мы слали три пакета, и вторая копия
            -- трижды звала `FireWeaponFromUnit` - а он сам играет ВЕСЬ залп.
            -- Три залпа по три снаряда и выглядят как несколько стреляющих
            -- врагов. Берём только первое событие залпа, остальные пропускаем.
            local now = _worldTime or 0
            -- Native volley identity distinguishes rapid separate attacks
            -- from duplicate callbacks for one native projectile group.
            -- The legacy time window is used only without a native ID.
            if enemyKeyStats.IsRepeatedVolley(owner,key,triggerArgs.name,triggerArgs.Volley,now) then
                -- Пропущенные считаем: без этого не увидеть, работает ли
                -- склейка залпа - числа «отправлено» выглядят одинаково и до
                -- правки, и после.
                enemyVolleySkipped = enemyVolleySkipped + 1

                if enemyVolleySkipped <= 200 or enemyVolleySkipped % 10 == 0 then
                    NetLog("enemies: same volley, not sending again (skipped " ..
                        tostring(enemyVolleySkipped) .. ", sent " .. tostring(shotStats.sent) .. ")")
                end

                return
            end

            enemyShotStamp = enemyShotStamp + 1

            local origin=GetLocation({Id=owner.ObjectId}) or aim
            NetSend(enemyKeyStats.PackEnemyShot(enemyShotStamp,key,tostring(triggerArgs.name),aim,origin,owner.ObjectId))
            shotStats.sent = shotStats.sent + 1

            -- Пишем КАЖДЫЙ выстрел, а не первые три.
            --
            -- Сверять залпы можно только рядом чисел с обеих копий: сколько
            -- пакетов ушло, сколько склеено, сколько сыграно. По трём строкам
            -- этого не видно, а дефект заказчика («на клиенте стреляют три
            -- врага, у хоста один тремя снарядами») ровно про соотношение.
            if shotStats.sent <= 200 or shotStats.sent % 25 == 0 then
                NetLog("enemies: shot #" .. tostring(enemyShotStamp) .. " " .. tostring(triggerArgs.name) ..
                    " from " .. key .. " at slot " .. tostring(targetSlot) .. " aim="..tostring(aimKind or "legacy").." (" .. tostring(shotStats.sent) .. ")")
            end
        end
    })

    NetLog("enemies: shot relay installed")
end

-- Хозяин поднял врага - вторая копия поднимает такого же.
--
-- Это и есть суть режима: мир ведёт хозяин. Раньше вторая копия разыгрывала
-- волны сама, и число врагов у копий не совпадало никогда - игра берёт его из
-- ЛИЧНОЙ прогрессии игрока (глубина, пройденные забеги, множитель от даров,
-- `CalcTotalSpawns` в `RoomManager.lua`), а прогрессия у каждого своя.
--
-- Порядок ровно тот же, каким поднимает врагов сама игра
-- (`RoomEvents.lua:594-624`), с двумя добавками:
--   `RequiredKill = true` - иначе враг не попадёт в `RequiredKillEnemies`
--   (`RoomManager.lua:4154`) и комната никогда не зачтётся зачищенной;
--   `IgnoreAI = true` - тело поднимается без собственного ИИ
--   (`RoomManager.lua:4120`), его ведёт сеть.
local function SpawnEnemyForKey(key, name, x, y, hp, maxHp)
    if EnemyData == nil or EnemyData[name] == nil or SpawnUnit == nil
        or SetupEnemyObject == nil or CurrentRun == nil then
        return false
    end

    local mine = MyHero()
    if mine == nil or mine.ObjectId == nil then
        return false
    end

    local at = GetLocation({ Id = mine.ObjectId })
    if at == nil or type(at.X) ~= "number" then
        return false
    end

    local ok, enemy = pcall(function()
        local built = DeepCopyTable(EnemyData[name])

Buddy.LoadAssist(name)
        built.ObjectId = SpawnUnit({
            Name = name,
            Group = "Standing",
            DestinationId = mine.ObjectId,
            OffsetX = x - at.X,
            OffsetY = y - at.Y,
            ForceToValidLocation = true,
        })

        if built.ObjectId == nil then
            return nil
        end

        built.RequiredKill = built.DamageType == "Enemy" and built.RequiredKill ~= false
        spawnHook.real(built, CurrentRun, { IgnoreAI = true })
pcall(Buddy.AssistVisual, built, false)
        -- Здоровье - хозяйское: своё игра считает по прогрессии второй копии.
        if hp ~= nil and maxHp ~= nil and maxHp > 0 then
            built.MaxHealth = maxHp
            built.Health = math.min(hp, maxHp)
        end
        if built.IsBoss then
            built.CannotDieFromDamage = true
        end
        return built
    end)

    if not ok or enemy == nil or enemy.ObjectId == nil then
        NetLog("enemies: could not raise " .. tostring(name) .. " for " .. key)
        return false
    end

    enemyKey[enemy.ObjectId] = key
    enemyByKey[key] = enemy
    enemyKeyStats.matched = enemyKeyStats.matched + 1

    if enemyKeyStats.matched <= 3 or enemyKeyStats.matched % 20 == 0 then
        NetLog(string.format("enemies: raised %s as %s (%d)", name, key, enemyKeyStats.matched))
    end

    return true
end

-- Готова ли комната принимать врагов.
--
-- Мало, чтобы совпало имя комнаты: при переходе игра ставит `CurrentRoom` на
-- новую комнату ДО загрузки карты (`RoomManager.lua:5087`), и целую секунду имя
-- уже новое, а мира ещё нет. Спрашиваем движок, какая карта загружена, и
-- проверяем, что своё тело поставлено.
enemyKeyStats.Spawn = SpawnEnemyForKey

enemyKeyStats.Ready = function(room)
    if enemyKeyStats.authorityRetirements then return false end
    if CurrentRun == nil or CurrentRun.CurrentRoom == nil or CurrentRoomName() ~= room then
        return false
    end

    if GetMapName ~= nil then
        local ok, map = pcall(GetMapName, {})
        if ok and type(map) == "string" and map ~= room then
            return false
        end
    end

    local mine = MyHero()
    return mine ~= nil and mine.ObjectId ~= nil and IsPlaced(mine.ObjectId)
end

-- Приказы на подъём, пришедшие раньше, чем вторая копия вошла в комнату.
--
-- Замерено: хозяин сказал поднять `RoomSimple01/SimpleMelee/1` в 23:53:12, а
-- вторая копия закончила вход в ту же комнату в 23:53:13 - секундой позже.
-- Приказ выполнялся в пустоту, и в бою у неё было `live=0` против `live=1` у
-- хозяина. Теперь такие приказы ждут своей комнаты, а не пропадают.
-- Довести до конца смерти, присланные хозяином. Зовётся насосом.
--
-- Сам вызов - тот же, которым убивает игра: тогда сработают лут, счётчики
-- зачистки и переход к следующей волне.
enemyKeyStats.DoKills = function()
    local list = enemyKeyStats.toKill or {}
    enemyKeyStats.toKill = {}

    local hurts = enemyKeyStats.toHurt
    enemyKeyStats.toHurt = {}

    for _, hit in ipairs(hurts or {}) do
        local victim = enemyByKey[hit.key]
        if victim == nil and hit.room == tostring(CurrentRoomName())
            and (_worldTime or 0)-hit.at >= 0 and (_worldTime or 0)-hit.at < 20
            and not (enemyKeyStats.dead and enemyKeyStats.dead[hit.key]) then
            enemyKeyStats.toHurt[#enemyKeyStats.toHurt+1] = hit
        end

        -- У второй копии удар хозяина по боссу не смертелен: смерть босса придёт
        -- вестью хозяина (`K`), когда её решит его `Damage` (см. `OnDeathMessage`).
        if victim ~= nil and Role() == "client" and not victim.IsDead
            and (victim.IsBoss == true or victim.Phases ~= nil
                or (EnemyData ~= nil and EnemyData[tostring(victim.Name)] ~= nil and EnemyData[tostring(victim.Name)].IsBoss == true))
            and (tonumber(victim.Health) or 0) > 0 and hit.amount >= victim.Health then
            if hit.delta then hit.delta.health = math.min(hit.delta.health, math.max(0,victim.Health-1))
            else hit.amount = math.max(0, math.floor(victim.Health) - 1) end
        end

        if victim ~= nil and victim.ObjectId ~= nil and not victim.IsDead and realDamage ~= nil
            and roomSync.ClampBossPeerHit(victim, hit) then
            local partner = CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil

            -- Присланное число - ИТОГОВЫЙ урон: копия напарника уже посчитала
            -- его со всеми множителями (`Combat.lua:750-753`). Второй раз
            -- множители считать нельзя: зеркало напарника для игры не игрок, и
            -- у каждого врага на такого атакующего `NonPlayerMultiplier = 8`
            -- (`EnemyData.lua:88`, у боссов 2). Замерено 27.09: хозяин бьёт на
            -- 25, у второй над тем же врагом `200`, враг с 138 hp умирает у
            -- неё с одного удара. Поэтому урон чистый (`PureDamage`), а
            -- вздрагивание и вспышку, которые игра рисует только в нечистой
            -- ветке (`Combat.lua:771-787`), ставим сами теми же вызовами.
            local args = {
                DamageAmount = hit.amount,
                CoopNetDamage = enemyKeyStats.ReceivedHealthDelta(victim,hit),
                IsCrit = hit.crit,
                SourceWeapon = hit.weapon,
                AttackerTable = partner,
                AttackerId = partner ~= nil and partner.ObjectId or nil,
                AttackerName = hit.sourceName,
                CoopNetSourcePlayer = hit.sourceKind=="P",
                EffectName = "CoopNet",
                CoopNetEcho = true,
                PureDamage = true,
            }

            if hit.amount > 0 then
                local blocked = false
                for effectName in pairs(victim.ActiveEffects or {}) do
                    local effectData = EffectData ~= nil and EffectData[effectName] or nil
                    if effectData ~= nil and effectData.BlockDamageAnimation then
                        blocked = true
                    end
                end

                if victim.DamagedAnimation ~= nil and not blocked then
                    pcall(SetAnimation, { DestinationId = victim.ObjectId, Name = victim.DamagedAnimation })
                end

                if GenericDamagePresentation ~= nil then
                    thread(GenericDamagePresentation, victim, args)
                end
            end

            -- Damage may enter a yielding native boss death presentation.
            -- The engine scheduler must own its continuation, as it owns Kill.
            thread(realDamage, victim, args)
        end
    end

    for _, key in ipairs(list) do
        local enemy = enemyByKey[key]

        -- У хозяина босс уже умирает своей смертью (здоровье 0, идёт его
        -- презентация) - весть второй о том же ударе не нужна. Замерено 28.09:
        -- `FINISH Harpy`, и через 26 мс `boss Harpy removed on this copy` у
        -- ХОЗЯИНА - её отчёт о смерти снёс тело посреди штатной смерти Мегеры.
        local dying = enemy ~= nil and Role() == "host" and not enemy.IsDead and (tonumber(enemy.Health) or 0) <= 0
            and (enemy.IsBoss == true or enemy.Phases ~= nil or (EnemyData ~= nil and EnemyData[tostring(enemy.Name)] ~= nil
                and EnemyData[tostring(enemy.Name)].IsBoss == true))
        if dying then
            NetLog("enemies: boss " .. tostring(enemy.Name) .. " is already dying here, the partner's report is not needed")
        end

        if enemy ~= nil and enemy.ObjectId ~= nil and not enemy.IsDead and realKill ~= nil and not dying then
            local partner = CurrentRun ~= nil and rawget(CurrentRun, "Hero2") or nil

            -- Босс умирает игровой смертью, в своём потоке.
            --
            -- Смерть босса у игры - это `Kill` -> `KillEnemy`: счёт убийств в
            -- профиле (`GameState.EnemyKills`, `Combat.lua:1888`) и сцена
            -- смерти `OnDeathFunctionName` (`Combat.lua:3201`). У Аида именно
            -- сцена засчитывает побег: `HadesKillPresentation` ->
            -- `ShowRunClearScreen` -> `RecordRunCleared`. Сцена ждёт (`wait`),
            -- поэтому игра зовёт `Kill` из потока события урона. Раньше здесь
            -- `Kill` звался прямо из насоса, уходил в сцену и не возвращался, и
            -- босса сносили `Destroy` ДО `Kill` - а `Kill` на мёртвом выходит
            -- сразу. Замерено 28.09 09:36: у второй за 51 забег побед 0, Аид не
            -- повержен ни разу, хотя до Персефоны она дошла дважды.
            local data = EnemyData ~= nil and EnemyData[tostring(enemy.Name)] or nil
            local heavy = enemy.Phases ~= nil or enemy.IsBoss == true
                or (data ~= nil and data.IsBoss == true)

            -- У боссов смерть по фазам, и обычный Kill по ним не проходит.
            --
            -- Замерено на Мегере: хозяин добил её (BK boss dead=true), приказ
            -- дошёл (partner's copy died, killing A_Boss01/Harpy/1), а на
            -- зеркале она осталась стоять с полным здоровьем - HZ harpy=true
            -- dead=nil hp=5060. Мешает ветка ictim.Phases (Combat.lua:817)
            -- и неуязвимость между фазами: зеркалу они ни к чему, его смерть
            -- решает хозяин.
            enemy.Phases = nil
            enemy.CurrentPhase = nil
            enemy.CannotDieFromDamage = nil
            enemy.InvulnerableFlags = {}
            enemy.Health = 0

            if not heavy and not enemy.PostFuseRevive then
                SetUnitProperty({DestinationId=enemy.ObjectId, Property="NoAllegiance", Value=true})
                SetThingProperty({DestinationId=enemy.ObjectId, Property="StopsProjectiles", Value=false})
            end
            local killArgs = {
                AttackerTable = partner,
                AttackerId = partner ~= nil and partner.ObjectId or nil,
                EffectName = "CoopNet",
                CoopNetEcho = true,
                SkipDestroy = enemy.PostFuseRevive == true,
            }
            if enemy.FuseActivated and PostActivatFusePresentation then
                PostActivatFusePresentation(enemy)
            end

            if heavy then
                -- `thread` игры запускает поток сразу (`Main.lua:575`), а
                -- `KillEnemy` первой строкой ставит `IsDead`: проверка ниже
                -- видит смерть, пока сцена идёт своим потоком.
                thread(realKill, enemy, killArgs)
                NetLog("enemies: boss " .. tostring(enemy.Name) .. " dies by the game's own Kill here, dead=" ..
                    tostring(enemy.IsDead) .. " death scene " .. tostring(enemy.OnDeathFunctionName or (data and data.OnDeathFunctionName)))
            else
                -- Elysium rebirth/death functions yield as well as bosses.
                -- pcall aborts their continuation across the native C boundary.
                thread(realKill, enemy, killArgs)
            end

            -- Не умер - убираем сами.
            --
            -- На боссе Kill не срабатывает и без фаз: замерено, хозяин добил
            -- Мегеру (BB host boss dead=true), приказ дошёл, а на зеркале она
            -- осталась стоять (live=5 A_Boss01/Harpy/1). Смерть зеркала решает
            -- хозяин, поэтому здесь тело просто убирается: иначе комната у
            -- второй копии никогда не считается зачищенной.
            if not enemy.IsDead then
                enemy.IsDead = true
                enemy.Health = 0

                if RequiredKillEnemies ~= nil then
                    RequiredKillEnemies[enemy.ObjectId] = nil
                end

                if ActiveEnemies ~= nil then
                    ActiveEnemies[enemy.ObjectId] = nil
                end

                if RemoveEnemyUI ~= nil then
                    pcall(RemoveEnemyUI, enemy)
                end
                pcall(Destroy, { Id = enemy.ObjectId })
                NetLog("enemies: " .. tostring(enemy.Name) .. " would not die, removed it")
            end
        end
    end
end

-- Под ключ хозяина - свой враг, если он есть; свой расставлен картой, но ещё
-- не поднят - ждём его (`OwnHere`); иначе зеркало.
enemyKeyStats.Place = function(key, name, x, y, hp, maxHp)
    TakeEnemyKey(key, name, x, y, hp, maxHp)
    if enemyByKey[key] ~= nil then
pcall(Buddy.AssistVisual, enemyByKey[key], false)
        return
    end

    if enemyKeyStats.OwnHere(name) then
        local item = enemyKeyStats.queue[#enemyKeyStats.queue]
        if item ~= nil and item.key == key then
            item.own = true
        end
        NetLog("enemies: " .. key .. " - our own " .. tostring(name) .. " is on the map, waiting for it instead of a mirror")
        return
    end

    SpawnEnemyForKey(key, name, x, y, hp, maxHp)
end

enemyKeyStats.Drain = function()
    local queue = enemyKeyStats.orders
    if queue == nil or #queue == 0 then
        return
    end

    local now = _worldTime or 0
    local kept = {}

    for _, item in ipairs(queue) do
        if enemyByKey[item.key] ~= nil or (enemyKeyStats.dead ~= nil and enemyKeyStats.dead[item.key]) then
            -- уже поднят или уже мёртв - ничего не делаем
        elseif enemyKeyStats.Ready(item.room) then
            enemyKeyStats.Place(item.key, item.name, item.x, item.y, item.hp, item.maxHp)
        elseif now - item.at < 30.0 and now >= item.at then
            kept[#kept + 1] = item
        end
    end

    enemyKeyStats.orders = kept
end

local function OnEnemySpawnMessage(text)
    local key, name, x, y, hp, maxHp = string.match(text, "^S (%S+) (%S+) (-?%d+) (-?%d+) (%d+) (%d+)$")
    if key == nil then
        key, name, x, y = string.match(text, "^S (%S+) (%S+) (-?%d+) (-?%d+)$")
    end
    if key == nil then
        return false
    end
    hp = tonumber(hp)
    maxHp = tonumber(maxHp)

    if Role() ~= "client" or CurrentRun == nil then
        return true
    end

    -- NPC и союзников не поднимаем, в Доме - ничего: у каждой копии свой сюжет
    -- (та же граница, что у отправки в `InstallEnemyKeys`).
    local data = EnemyData ~= nil and EnemyData[name] or nil
    if data == nil or (data.DamageType ~= "Enemy" and not data.ToggleTrap and data.FuseDuration == nil)
        or name == "GunBombUnit" or CurrentDeathAreaRoom ~= nil then
        enemyStats.skipped = (enemyStats.skipped or 0) + 1
        if enemyStats.skipped <= 5 or enemyStats.skipped % 20 == 0 then
            NetLog("enemies: not raising " .. key .. " - not an enemy here (" .. tostring(data and data.DamageType) ..
                ", house " .. tostring(CurrentDeathAreaRoom ~= nil) .. ")")
        end
        return true
    end

    enemyStats.took = (enemyStats.took or 0) + 1
    if enemyStats.took <= 20 or enemyStats.took % 20 == 0 then
        NetLog("enemies: got an order to raise " .. key .. " (" .. tostring(enemyStats.took) .. ")")
    end

    if enemyByKey[key] ~= nil then
        return true
    end

    -- Того, о чьей смерти уже сказали, поднимать нечего.
    if enemyKeyStats.dead ~= nil and enemyKeyStats.dead[key] then
        enemyKeyStats.BindDeadPreplacedFuse(key,name,tonumber(x),tonumber(y))
        return true
    end

    -- Приказ откладывается, пока своя комната не готова принимать врагов.
    local room = string.match(key, "^([^/]+)/")

    if room ~= nil and not enemyKeyStats.Ready(room) then
        enemyKeyStats.orders = enemyKeyStats.orders or {}
        enemyKeyStats.orders[#enemyKeyStats.orders + 1] =
            { key = key, name = name, x = tonumber(x), y = tonumber(y), room = room, at = _worldTime or 0,
              hp = hp, maxHp = maxHp }
        return true
    end

    -- Сначала пробуем узнать своего: если вторая копия всё же успела поднять
    -- этого врага сама, второй такой же не нужен.
    enemyKeyStats.Place(key, name, tonumber(x), tonumber(y), hp, maxHp)

    return true
end

-- Рождает ли выстрел врага своим снарядом: `Projectile` оружия, у снаряда
-- `SpawnOnDetonate`, и это имя - юнит (`EnemyData`), а не лужа-снаряд.
enemyKeyStats.shotSpawns = {}

function enemyShotSpawnsUnit(weapon)
    local enemyShotSpawns = enemyKeyStats.shotSpawns
    local known = enemyShotSpawns[weapon]
    if known ~= nil then
        return known
    end

    local spawns = false
    local projectile = GetBaseDataValue({ Type = "Weapon", Name = weapon, Property = "Projectile" })

    if type(projectile) == "string" and projectile ~= "null" then
        local born = GetBaseDataValue({ Type = "Projectile", Name = projectile, Property = "SpawnOnDetonate" })
        spawns = type(born) == "string" and born ~= "null" and EnemyData ~= nil and EnemyData[born] ~= nil
        if spawns then
            NetLog("enemies: shot " .. weapon .. " gives birth to " .. born ..
                " - they come from the host by key, the shot is not replayed here")
        end
    end

    enemyShotSpawns[weapon] = spawns
    return spawns
end

function enemyKeyStats.PlayEnemyShot(text)
    local stamp,key,weapon,ax,ay,ox,oy,facing=enemyKeyStats.DecodeEnemyShot(text)
    if stamp == nil then
        return false
    end

    if Role() ~= "client" or CurrentRun == nil or FireWeaponFromUnit == nil then
        return true
    end

    -- Один выстрел - один снаряд.
    --
    -- UDP приносит пакеты и по два раза; без своей отметки повтор давал второй
    -- снаряд из того же выстрела, и заказчик видел «несколько снарядов там, где
    -- в оригинале один». Для урона такая отметка была с самого начала, для
    -- выстрелов её забыли.
    local seen = stamp .. "/" .. key
    if enemyShotSeen[seen] then
        return true
    end

    enemyShotSeen[seen] = true

    local enemy = enemyByKey[key]

    -- Выстрел, снаряд которого рождает врага, не повторяем: враги приходят от
    -- хозяина по ключу. Замерено 28.09 на мини-боссе `A_MiniBoss04`: у второй
    -- `played shot SpawnSplitterFragment from .../HeavyRangedSplitterMiniboss/1`
    -- - осколки рождались у неё сами, и к ним ещё приходили хозяйские по
    -- ключам: живых у хозяина 3, у второй 13. Такие снаряды - с
    -- `SpawnOnDetonate` на юнит (EnemyProjectiles.sjson: осколки, зубы Гидры,
    -- тени, мины, надгробия Аида, клоны).
    local spawnsUnit=enemyShotSpawnsUnit(weapon)

    -- A death power can arrive after K has removed its owner. Keep the real
    -- projectile, without reviving a visible/targetable enemy or a second soul.
    if enemy==nil or enemy.ObjectId==nil or not IsPlaced(enemy.ObjectId) then
        local room,name=string.match(key,"^([^/]+)/([^/]+)/")
        if ox==nil or room~=tostring(CurrentRoomName()) or EnemyData[name]==nil then return true end
        local mine=MyHero()
        local at=mine and GetLocation({Id=mine.ObjectId})
        if at==nil then return true end
        local id=SpawnUnit({Name=name,Group="Standing",DestinationId=mine.ObjectId,
            OffsetX=tonumber(ox)-at.X,OffsetY=tonumber(oy)-at.Y,DoActivatePresentation=false})
        if id==nil then return true end
        enemy=ShallowCopyTable(enemy or EnemyData[name])
        enemy.ObjectId,enemy.Name,enemy.IsDead=id,name,true
        enemy.Health,enemy.MaxHealth=nil,nil
        enemy.CoopNetEmitter=true
        enemy.SkipModifiers,enemy.RequiredKill=true,false
        SetAlpha({Id=id,Fraction=0})
        -- This source emits only the relayed shot. Native destruction must
        -- not fire the template's own death weapon a second time at cleanup.
        SetUnitProperty({DestinationId=id,Property="OnDeathWeapon",Value="null"})
        SetUnitProperty({DestinationId=id,Property="NoAllegiance",Value=true})
        SetThingProperty({DestinationId=id,Property="StopsUnits",Value=false})
        SetThingProperty({DestinationId=id,Property="StopsProjectiles",Value=false})
        -- A projectile source is not a combatant. PureDamage and native
        -- homing must never select it after its real owner has died.
        SetLifeProperty({DestinationId=id,Property="HomingEligible",Value=false})
        SetLifeProperty({DestinationId=id,Property="JumpTargetEligible",Value=false})
        SetInvulnerable({Id=id})
        AttachLua({Id=id,Table=enemy})
        -- SpawnUnit offsets choose a placement region. A death emitter must
        -- use the actual relayed origin, not a random point near our hero.
        Teleport({Id=id,DestinationId=mine.ObjectId,OffsetX=tonumber(ox)-at.X,OffsetY=tonumber(oy)-at.Y})
        enemyKey[id]=key
        local emitter=enemy
        local emitterRoom=tostring(CurrentRoomName())
        thread(function()
            wait(5)
            if enemyKey[id]==key then enemyKey[id]=nil end
            if emitterRoom==tostring(CurrentRoomName()) and IsPlaced(id) then Destroy({Id=id}) end
        end)
    end

    -- Стреляем в ТОЧКУ, где цель была в миг выстрела у хозяина, а не в живое
    -- тело: тело здесь стоит уже не там, и снаряд уходил в другую сторону.
    if enemyShotMarker == nil or not IsPlaced(enemyShotMarker) then
        local ok, spawned = pcall(SpawnObstacle, {
            Name = "InvisibleTarget",
            Group = "Standing",
            DestinationId = enemy.ObjectId,
            OffsetX = 0,
            OffsetY = 0,
        })

        enemyShotMarker = ok and spawned or nil
    end

    local targetId = enemyShotMarker

    if targetId ~= nil then
        local at = GetLocation({ Id = targetId })
        if at ~= nil and type(at.X) == "number" then
            pcall(Teleport, {
                Id = targetId,
                DestinationId = targetId,
                OffsetX = tonumber(ax) - at.X,
                OffsetY = tonumber(ay) - at.Y,
            })
        end
    else
        local mine = MyHero()
        targetId = mine ~= nil and mine.ObjectId or nil
    end

    if targetId == nil then
        return true
    end

    enemyKeyStats.ApplyEnemyShotFacing(enemy,facing)
if weapon == "DusaFreezeShotSpray" or weapon == "DusaFreezeShotSpread" then
  pcall(Buddy.AssistVisual, enemy, weapon)
end
    enemyKeyStats.replayingShot = true
    if spawnsUnit then
        -- Show the native projectile; its gameplay unit comes through S once.
        SetProjectileProperty({DestinationId=enemy.ObjectId,WeaponName=weapon,
            Property="SpawnOnDetonate",Value="null",ValueChangeType="Absolute"})
    end
    local ok, err = pcall(FireWeaponFromUnit, {
        Weapon = weapon,
        Id = enemy.ObjectId,
        DestinationId = targetId,
        AutoEquip = true,
    })
    enemyKeyStats.replayingShot = false

    shotStats.played = shotStats.played + 1
    if shotStats.played <= 200 or shotStats.played % 25 == 0 then
        NetLog("enemies: played shot #" .. tostring(stamp) .. " " .. weapon .. " from " .. key ..
            " -> " .. tostring(ok) .. " " .. tostring(err) .. " (" .. tostring(shotStats.played) .. ")")
    end

    return true
end

local function OnEnemyShotMessage(text)
    if not string.match(text,"^F2? %d+ ") then return false end
    enemyKeyStats.shotQueue=enemyKeyStats.shotQueue or {}
    if #enemyKeyStats.shotQueue<256 then
        enemyKeyStats.shotQueue[#enemyKeyStats.shotQueue+1]={text=text,room=tostring(CurrentRoomName())}
    end
    return true
end

function enemyKeyStats.PumpEnemyShots()
    local queue=enemyKeyStats.shotQueue or {}
    local used={} local index,played=1,0 local room=tostring(CurrentRoomName())
    -- A native Weapon has one pending FireRequest, consumed on its next update.
    -- Keep the eight-shot budget for independent NPCs and weapons.
    while index<=#queue and played<8 do
        local event=queue[index]
        local stamp,key,weapon=enemyKeyStats.DecodeEnemyShot(event.text)
        local group=key and weapon and key.."\0"..weapon
        local duplicate=stamp and key and enemyShotSeen[stamp.."/"..key]
        if event.room~=room or duplicate then
            table.remove(queue,index)
        elseif group and used[group] then
            index=index+1
        else
            table.remove(queue,index)
            if group then used[group]=true end
            enemyKeyStats.PlayEnemyShot(event.text)
            played=played+1
        end
    end
end

local function OnAttackMessage(text)
    if Buddy.OnPeerFeatures(text) then return true end
    local slot, weapon = string.match(text, "^A (%d) (%S+)$")
    if slot == nil then
        return false
    end

    if not RELAY_ATTACKS then
        -- Swallowed rather than acted on: an older build on the other end could
        -- still be sending these, and repeating the shot would double it.
        return true
    end

    if Role() ~= "client" or CurrentRun == nil then
        return true
    end

    local hero = (slot == "1") and CurrentRun.Hero or rawget(CurrentRun, "Hero2")
    if hero == nil or hero.ObjectId == nil then
        return true
    end

    -- A swing is three things, and firing the weapon is only one of them.
    --
    -- FireWeaponFromUnit spawns the hitbox and the damage, and nothing you can
    -- see: the sword's projectile is literally invisible (Graphic = "null" in
    -- PlayerProjectiles.sjson). The swing itself is FireGraphic on the body, and
    -- the arc of the blade is FireFx laid over it. The game's own enemy AI does
    -- exactly this - SetAnimation, then CreateAnimation, then fire the weapon
    -- (EnemyAI.lua:2396-2408) - so a mirrored swing is built the same way.
    -- The names live in the game's own weapon data, not in the Lua WeaponData
    -- table - reading them there gave nil and the swing came out bare.
    local swing = GetBaseDataValue({ Type = "Weapon", Name = weapon, Property = "FireGraphic" })
    local arc = GetBaseDataValue({ Type = "Weapon", Name = weapon, Property = "FireFx" })

    if type(swing) == "string" and swing ~= "null" then
        SetAnimation({ Name = swing, DestinationId = hero.ObjectId })
    end

    if type(arc) == "string" and arc ~= "null" then
        CreateAnimation({ Name = arc, DestinationId = hero.ObjectId })
    end

    -- AutoEquip lets the weapon be swung even though this copy never equipped it
    -- through the usual input path.
    Buddy.NoAimLine(hero.ObjectId, weapon)
    FireWeaponFromUnit({ Weapon = weapon, Id = hero.ObjectId, DestinationId = hero.ObjectId, AutoEquip = true })
    NetLog("attack: repeating " .. weapon .. " on player " .. slot .. ", body " .. tostring(hero.ObjectId) ..
        " with " .. tostring(swing) .. "/" .. tostring(arc))
    return true
end
roomSync.Depth = function()
    if CurrentRun == nil then
        return 0
    end

    -- У игры это уже посчитано: GetRunDepth (RunManager.lua:1779) - единица
    -- плюс пройденные комнаты, с поправкой DepthSkip на особых.
    if GetRunDepth ~= nil then
        local ok, depth = pcall(GetRunDepth, CurrentRun)
        if ok and type(depth) == "number" then
            return depth
        end
    end

    local history = CurrentRun.RoomHistory
    return (history ~= nil and #history or 0) + 1
end
roomSync.InstallWorld = function()
    if roomSync.worldInstalled or Harpy3MapTransition == nil or IsSecretDoorEligible == nil then return end
    roomSync.worldInstalled = true
    roomSync.nativeArenaTransition = Harpy3MapTransition
    Harpy3MapTransition = function(enemy, run)
        if Role() == "client" then return end
        local scope = roomSync.ActivityScope()
        roomSync.arenaScope = scope
        roomSync.arenaPhase = (run.CurrentRoom.CurrentPhase or 2) + 1
        roomSync.arenaEnemy = enemyKey[enemy.ObjectId] or "@Harpy3"
        roomSync.worldSentAt = nil
        return roomSync.nativeArenaTransition(enemy, run)
    end
    roomSync.nativeHadesTransition = HadesPhaseTransition
    if roomSync.nativeHadesTransition then
        HadesPhaseTransition = function(boss, run, stage)
            local key = enemyKey[boss.ObjectId]
            if Role() == "host" and key == "D_Boss01/Hades/1" then
                local scope = roomSync.ActivityScope()
                roomSync.hadesPhase = { scope = scope, phase = boss.CurrentPhase + 1 }
                roomSync.worldSentAt = nil
            end
            return roomSync.nativeHadesTransition(boss, run, stage)
        end
    end
end
roomSync.OnWorld = function(text)
    local scope, phase, key = string.match(text, "^WP (%S+) (%d+) (%S+)$")
    if scope then
        if Role() == "client" and scope == roomSync.ActivityScope() then
            phase = tonumber(phase)
            if phase >= 3 and phase <= 4 then
                if roomSync.peerArenaScope ~= scope then roomSync.peerArenaPhase = nil end
                roomSync.peerArenaScope, roomSync.peerArenaEnemy = scope, key
                roomSync.peerArenaPhase = math.max(roomSync.peerArenaPhase or 2, phase)
            end
        end
        return true
    end
    scope, phase = string.match(text, "^HPH (D_Boss01/%S+) ([23])$")
    if scope then
        if Role() == "client" and scope == roomSync.ActivityScope() then
            local state = roomSync.peerHadesPhase
            local number = tonumber(phase)
            if not state or state.scope ~= scope or state.vm ~= roomSync.peerVM or number > state.phase then
                roomSync.peerHadesPhase = { scope = scope, vm = roomSync.peerVM, phase = number }
            end
        end
        return true
    end
    local maximum
    scope, maximum = string.match(text, "^HPM (D_Boss01/%S+) (%d+)$")
    if scope then
        maximum = tonumber(maximum)
        if Role() == "client" and scope == roomSync.ActivityScope() and maximum > 0 and maximum <= 100000000 then
            roomSync.peerHadesMaximum = { scope = scope, vm = roomSync.peerVM, health = maximum / 100 }
        end
        return true
    end
return false
end
roomSync.ApplyHadesPhase = function(scope)
    local key = "D_Boss01/Hades/1"
    local boss = enemyByKey[key]
    if not boss or boss.IsDead then return end
    local maximum = roomSync.peerHadesMaximum
    if maximum and maximum.scope == scope and maximum.vm == roomSync.peerVM then
        boss.MaxHealth = maximum.health
    end
    local state = roomSync.peerHadesPhase
    if not state or state.scope ~= scope or state.vm ~= roomSync.peerVM or not roomSync.nativeHadesTransition
        or boss.InTransition or not boss.CurrentPhase or not boss.Phases
        or boss.CurrentPhase >= state.phase then return end
    local blocks = CurrentRun.BlockTimerFlags or {}
    if blocks.StartRoom or blocks.BossIntro or blocks.Dialog then return end

    local phase = boss.CurrentPhase + 1
    if boss.CoopNetHadesPhaseAttempt == phase then return end
    local stageNumber = 1
    for _, stage in ipairs(boss.AIStages or {}) do
        if stage.TransitionFunction == "HadesPhaseTransition" then
            stageNumber = stageNumber + 1
            if stageNumber == phase then
                boss.CoopNetHadesPhaseAttempt = phase
                local run = CurrentRun
                local room = run.CurrentRoom
                thread(function()
                    if CurrentRun ~= run or run.CurrentRoom ~= room or boss.IsDead then return end
                    boss.Phases = math.max(boss.Phases, phase)
                    local ok, err = pcall(roomSync.nativeHadesTransition, boss, run,
                        { SetHealthPercent = stage.SetHealthPercent })
                    if CurrentRun ~= run or run.CurrentRoom ~= room or boss.IsDead then return end
                    local health = enemyKeyStats.seenHostHealth and enemyKeyStats.seenHostHealth[key]
                    if health then boss.Health = math.max(1, health.health) end
                    if not ok then NetLog("enemies: Hades phase replay failed " .. tostring(err)) end
                end)
                return
            end
        end
    end
end

roomSync.PumpWorld = function()
    if CurrentRun == nil or CurrentDeathAreaRoom ~= nil then return end
    local scope, now = roomSync.ActivityScope(), _worldTime or 0
    if Role() == "host" then
        if roomSync.worldSentAt and now >= roomSync.worldSentAt and now-roomSync.worldSentAt < 0.5 then return end
        roomSync.worldSentAt = now
        if roomSync.arenaScope == scope and roomSync.arenaEnemy then
            NetSend("WP " .. scope .. " " .. roomSync.arenaPhase .. " " .. roomSync.arenaEnemy)
        end
        if string.match(scope, "^D_Boss01/") then
            local boss = enemyByKey["D_Boss01/Hades/1"]
            if boss and not boss.IsDead and boss.MaxHealth and boss.MaxHealth > 0 and boss.MaxHealth <= 1000000 then
                NetSend(string.format("HPM %s %d", scope, math.floor(boss.MaxHealth * 100 + 0.5)))
            end
        end
        if roomSync.hadesPhase and roomSync.hadesPhase.scope == scope then
            NetSend("HPH " .. scope .. " " .. roomSync.hadesPhase.phase)
        end
        return
    end
    if not enemyKeyStats.Ready(tostring(CurrentRoomName())) then return end
    roomSync.ApplyHadesPhase(scope)
    if roomSync.arenaApplyingScope ~= scope then
        roomSync.arenaApplying, roomSync.arenaApplyingScope = nil, scope
    end
    if roomSync.peerArenaScope == scope and roomSync.peerArenaPhase and not roomSync.arenaApplying then
        local phase = CurrentRun.CurrentRoom.CurrentPhase or 2
        local enemy = enemyByKey[roomSync.peerArenaEnemy]
        if enemy == nil and roomSync.peerArenaEnemy == "@Harpy3" then
            for _, candidate in pairs(ActiveEnemies or {}) do
                if candidate.Name == "Harpy3" and not candidate.IsDead then enemy=candidate break end
            end
        end
        local blocks = CurrentRun.BlockTimerFlags or {}
        if phase < roomSync.peerArenaPhase and enemy and roomSync.nativeArenaTransition
            and blocks.BossIntro == nil and blocks.Dialog == nil and (roomSync.choosing or 0)==0 then
            roomSync.arenaApplying = true
            local run = CurrentRun
            thread(function()
                local ok, failure = xpcall(function()
                    roomSync.nativeArenaTransition(enemy, run)
                end, function(err)
                    CoopNetDiagnostic("arena-error", {operation="Harpy3MapTransition", error=err})
                    return err
                end)
                if roomSync.arenaApplyingScope == scope then roomSync.arenaApplying = nil end
                if not ok then error(failure, 0) end
                NetLog("arena: native phase=" .. tostring(run.CurrentRoom.CurrentPhase))
            end)
        end
    end
end
function enemyKeyStats.AdoptPreplacedFuses()
    if Role()~="host" or CurrentDeathAreaRoom~=nil or not CurrentRun or not ActiveEnemies then return 0 end
    local room=CurrentRoomName()
    if type(room)~="string" or not room:match("^[%w_%-]+$") or not enemyKeyStats.Ready(room) then return 0 end
    local count=0
    for id,enemy in pairs(ActiveEnemies) do
        local name=type(enemy)=="table" and enemy.Name
        local health=type(enemy)=="table" and tonumber(enemy.Health)
        local maximum=type(enemy)=="table" and tonumber(enemy.MaxHealth)
        if enemyKeyStats.IsPreplacedFuse(id,enemy) and enemyKey[id]==nil and IsPlaced(id) then
            -- Map actors can already exist before SetupEnemyObject is wrapped.
            -- The host assigns an opaque key; the peer matches its own actor by
            -- the existing S name/location path, never by assuming equal IDs.
            local key=room.."/"..name.."/map-"..tostring(id)
            local previous=enemyByKey[key]
            local at=GetLocation({Id=id})
            if (previous==nil or previous==enemy) and at and type(at.X)=="number" and type(at.Y)=="number"
                and at.X==at.X and at.Y==at.Y and math.abs(at.X)<math.huge and math.abs(at.Y)<math.huge then
                enemyKey[id],enemyByKey[key]=key,enemy
                Buddy.ApplyWorldDeathWeapons(enemy)
                NetSend(string.format("S %s %s %d %d %d %d",key,name,math.floor(at.X),math.floor(at.Y),math.floor(health),math.floor(maximum)))
                count=count+1
                NetLog("traps: adopted existing fuse "..key)
            end
        end
    end
    return count
end

roomSync.InstallFuseAuthority = function()
    if roomSync.realFuse or ActivateFuse == nil then return end
    roomSync.realFuse = ActivateFuse
    Buddy.fuseAuthority = true
    roomSync.fuseStarted = {}
    roomSync.fuseState = {}
    ActivateFuse = function(enemy, ...)
        if enemy == nil then return end
        local bomb = Buddy.GunBombRecord(enemy)
        local bombs = bomb and Buddy.GunBombContext()
        if bombs and bomb.context == bombs and enemy.Name == "GunBombUnit" then
            -- SpawnCap uses FizzleOldSpawn -> ActivateFuse, including when
            -- the weapon belongs to the client. This is a player-owned unit,
            -- so the host-only rule for world traps does not own its fuse.
            if bomb.owner == bombs.mine then
                Buddy.NoteGunBombFuse(bomb, enemy)
                return roomSync.realFuse(enemy, ...)
            end
            return
        end
        local key = enemyKey[enemy.ObjectId]
        if Role()=="client" then
            if key then NetSend("AF "..key) end
            return
        end
        if key and not enemy.FuseActivated and not enemy.IsDead then
            roomSync.fuseStarted[key] = _worldTime or 0
            roomSync.fuseState[key] = nil
        end
        return roomSync.realFuse(enemy,...)
    end
end

roomSync.OnFuse = function(text)
    local key = string.match(text,"^AF (%S+)$")
    if key then
        if Role()=="host" then
            roomSync.fuseRequests = roomSync.fuseRequests or {}
            roomSync.fuseRequests[key]=true
        end
        return true
    end
    local serial, room, phase, target, duration, radius = string.match(text,"^AX (%d+) (%S+) ([AR]) (%S+) (%d+) (%d+)$")
    if serial==nil then serial, room, phase, target, duration = string.match(text,"^AX (%d+) (%S+) ([AR]) (%S+) (%d+)$") end
    if serial == nil then return false end
    if Role()=="client" and room==tostring(CurrentRoomName()) then
        roomSync.fuseQueue=roomSync.fuseQueue or {}
        local version=tonumber(serial)
        local old=roomSync.fuseQueue[target]
        if old==nil or version>=old.serial then
            roomSync.fuseQueue[target]={serial=version,room=room,phase=phase,key=target,duration=tonumber(duration)/1000,radius=tonumber(radius),at=_worldTime or 0}
        end
    end
    return true
end

roomSync.PumpFuses = function()
    enemyKeyStats.AdoptPreplacedFuses()
    if roomSync.realFuse == nil then return end
    if Role()=="host" then
        local requests=roomSync.fuseRequests or {}
        roomSync.fuseRequests={}
        for key in pairs(requests) do
            local enemy=enemyByKey[key]
            if enemy and enemy.FuseDuration and not enemy.IsDead and not enemy.FuseActivated then thread(ActivateFuse,enemy) end
        end
        local now=_worldTime or 0
        if now-(roomSync.fuseSendAt or -99)<0.2 then return end
        roomSync.fuseSendAt=now
        for key,started in pairs(roomSync.fuseStarted) do
            local enemy=enemyByKey[key]
            if enemy and not enemy.IsDead and IsPlaced(enemy.ObjectId) then
                local phase=enemy.FuseActivated and "A" or "R"
                local state=roomSync.fuseState[key]
                if state==nil or state.phase~=phase then
                    roomSync.fuseSerial=(roomSync.fuseSerial or 0)+1
                    state={phase=phase,serial=roomSync.fuseSerial}
                    roomSync.fuseState[key]=state
                end
                local duration=phase=="A" and math.max(0,(enemy.FuseDuration or 0)-(now-started)) or 0
                local radius=0
                if enemy.FuseWarningWeapon then
                    radius=tonumber(GetProjectileProperty({Id=enemy.ObjectId,WeaponName=enemy.FuseWarningWeapon,Property="DamageRadius"})) or 0
                end
                NetSend("AX "..state.serial.." "..tostring(CurrentRoomName()).." "..phase.." "..key.." "..math.floor(duration*1000+0.5).." "..math.floor(radius+0.5))
            end
        end
        return
    end
    local queue=roomSync.fuseQueue or {}
    roomSync.fuseQueue={}
    roomSync.fuseSeen=roomSync.fuseSeen or {}
    for _,event in pairs(queue) do
        local enemy=enemyByKey[event.key]
        if event.room~=tostring(CurrentRoomName()) then
            -- The map already owns removal of old-room objects and warnings.
        elseif enemy==nil and (_worldTime or 0)-(event.at or 0)<5 then
            roomSync.fuseQueue[event.key]=event
        elseif enemy and event.room==tostring(CurrentRoomName()) and event.serial>(roomSync.fuseSeen[event.key] or -1) then
            roomSync.fuseSeen[event.key]=event.serial
            if event.phase=="A" and not enemy.IsDead then
                enemy.FuseActivated=true
                enemy.CannotDieFromDamage=true
                -- Presentation and warning use the native trap's definition;
                -- only the host detonates it and announces native death.
                local visual=ShallowCopyTable(enemy)
                visual.FuseDuration=event.duration
                -- The repeated fuse state survives a lost initial VX. Own the
                -- warning here and suppress its duplicate transient relay.
                enemy.CoopFuseWarningManaged=true
                visual.FuseWarningAnimation=nil
                visual.FuseActivationSound=nil
                if enemy.FuseWarningAnimation then
                    StopAnimation({Name=enemy.FuseWarningAnimation,DestinationId=enemy.ObjectId,CoopNetEcho=true})
                    local radius=event.radius
                    if not radius or radius<=0 then
                        radius=enemy.FuseWarningWeapon and GetProjectileProperty({Id=enemy.ObjectId,WeaponName=enemy.FuseWarningWeapon,Property="DamageRadius"})
                    end
                    -- Some native traps expose no projectile radius before
                    -- the first blast. Native presentation still creates the
                    -- warning with its animation's default radius.
                    if type(radius)~="number" or radius<=0 then radius=nil end
                    if event.duration>0 then
                        CreateAnimation({Name=enemy.FuseWarningAnimation,DestinationId=enemy.ObjectId,ScaleRadius=radius,CoopNetEcho=true})
                    end
                end
                thread(ActivateFusePresentation,visual)
            elseif event.phase=="R" and enemy.PostFuseRevive then
                enemy.CoopFuseWarningManaged=nil
                if enemy.FuseWarningAnimation then StopAnimation({Name=enemy.FuseWarningAnimation,DestinationId=enemy.ObjectId,CoopNetEcho=true}) end
                enemy.IsDead,enemy.FuseActivated=false,false
                enemy.Health=enemy.MaxHealth or enemy.Health
                enemy.CannotDieFromDamage=false
                enemyKeyStats.dead[event.key]=nil
                PostFuseRevivePresentation(enemy)
            end
            NetLog("traps: authoritative fuse "..event.phase.." "..event.key)
        end
    end
end

roomSync.InstallTraps = function()
    if roomSync.trapOn ~= nil or EnableRoomTraps == nil or DisableRoomTraps == nil then
        return
    end

    roomSync.trapOn = EnableRoomTraps
    roomSync.trapOff = DisableRoomTraps

    -- У второй копии СВОЙ набор волн, и он гасит ловушки не тогда.
    --
    -- Замерено в A_Combat03: `BlockDisableTraps=true` у второй копии против
    -- `nil` у хозяина, ловушки `SpikeTrapDeactivated/dwtrue` против
    -- `SpikeTrapIdle`. Значит `DisableRoomTraps` у неё звала её собственная
    -- встреча, которой хозяин не проигрывал. Поэтому местные переключения у
    -- второй копии не выполняются вовсе - ловушки ждут слова хозяина.
    EnableRoomTraps = function(...)
        if Role() == "client" then
            return
        end

        local ok, err = pcall(roomSync.trapOn, ...)

        if not ok then
            NetLog("traps: EnableRoomTraps said " .. tostring(err))
        end
    end

    DisableRoomTraps = function(...)
        if Role() == "client" then
            return
        end

        local ok, err = pcall(roomSync.trapOff, ...)

        if not ok then
            NetLog("traps: DisableRoomTraps said " .. tostring(err))
        end
    end

    NetLog("traps: the room trap switch is relayed now")
end

-- Шлём СОСТОЯНИЕ, а не событие переключения.
--
-- Первый заход слал сам вызов, и он приходил не вовремя: хозяин гасит ловушки
-- в `StartRoomUnthreadedEvents` при входе в комнату, когда вторая копия ещё
-- грузится, и её `DisableRoomTraps` перебирала ловушки ПРОШЛОЙ комнаты. В
-- забеге 1 из-за этого хозяин стоял в `SpikeTrapDeactivated`, а вторая в
-- `SpikeTrapIdle` - 35 расхождений в трёх комнатах. Состояние же можно
-- повторять сколько угодно раз, пока не сойдётся.
roomSync.TellTraps = function()
    if Role() ~= "host" or CurrentRun == nil or ActiveEnemies == nil then
        return
    end

    local traps, off = 0, 0

    for _, thing in pairs(ActiveEnemies) do
        if thing ~= nil and thing.ToggleTrap then
            traps = traps + 1

            if thing.DisableAIWhenReady == true or thing.AIDisabled == true then
                off = off + 1
            end
        end
    end

    if traps == 0 then
        return
    end

    local state = (off > 0) and "0" or "1"
    local line = tostring(CurrentRoomName()) .. " " .. state

    if roomSync.trapLine == line then
        return
    end

    roomSync.trapLine = line
    NetSend("H " .. line)
    NetLog("traps: here they are " .. (state == "1" and "on" or "off"))
end

roomSync.OnTraps = function(text)
    local room, want = string.match(text, "^H (%S+) ([01])$")
    if room == nil then
        return false
    end

    if Role() == "host" then
        return true
    end

    roomSync.trapRoom = room
    roomSync.trapWant = want
    return true
end

roomSync.DoTraps = function()
    if roomSync.trapWant == nil or Role() ~= "client" or roomSync.trapOn == nil then
        return
    end

    if CurrentRun == nil or CurrentRun.CurrentRoom == nil or ActiveEnemies == nil then
        return
    end

    if roomSync.trapRoom ~= CurrentRoomName() then
        return
    end

    local want = roomSync.trapWant == "1"
    local traps, wrong = 0, 0

    for _, thing in pairs(ActiveEnemies) do
        if thing ~= nil and thing.ToggleTrap then
            traps = traps + 1
            local off = (thing.DisableAIWhenReady == true or thing.AIDisabled == true)

            if off == want then
                wrong = wrong + 1
            end
        end
    end

    if traps == 0 or wrong == 0 then
        return
    end

    if want then
        pcall(roomSync.trapOn)
    else
        pcall(roomSync.trapOff)
    end

    NetLog("traps: the host has them " .. (want and "on" or "off") ..
        ", switching " .. wrong .. " of " .. traps)
end
local lastAt = { stream = 0, zoom = 0, report = 0, camera = 0, enemies = 0 }

local STREAM_EVERY = 1 / 30
local ZOOM_EVERY = 0.5
local REPORT_EVERY = 2.0
local CAMERA_EVERY = 0.1
-- Враги ехали втрое реже героев (10 Гц против 30), и на глаз это читается как
-- «заторможенная анимация»: зеркало получает новую точку раз в 100 мс и между
-- пакетами стоит, потому что свой ИИ у него погашен. Заказчик: «враг имеет
-- заторможенные анимации». Ставим тот же темп, что и у тел игроков.
local ENEMIES_EVERY = 1 / 30
loot.Pump=function()
    -- Звуки от хозяина играются в игровом потоке.
    local sounds = loot.toPlay

    if sounds ~= nil and #sounds > 0 and loot.realSound ~= nil then
        loot.toPlay = {}

        for _, want in ipairs(sounds) do
            local enemy = enemyByKey[want.key]

            if enemy ~= nil and enemy.ObjectId ~= nil then
                pcall(loot.realSound, { Name = want.name, Id = enemy.ObjectId })
                loot.played = (loot.played or 0) + 1
                if loot.played <= 40 then
                    NetLog("sound: played " .. tostring(loot.played) .. " " .. want.name .. " on " .. want.key)
                end
            end
        end
    end

    -- Статусы накладываются в игровом потоке: в потоке приёма пакетов работа с
    -- игрой вешает Lua.
    local statuses = loot.status

    if statuses ~= nil and #statuses > 0 and loot.realEffect ~= nil then
        loot.status = {}

        for _, want in ipairs(statuses) do
            local enemy = enemyByKey[want.key]
            local mine = want.source=="@" and CurrentRun and rawget(CurrentRun,"Hero2") or enemyByKey[want.source]

            if enemy ~= nil and enemy.ObjectId ~= nil and mine ~= nil then
                Buddy.ApplyBoons()
                -- Не отправлять обратно как свой (`Buddy.InstallEffectRelay`).
                Buddy.effectEcho[tostring(enemy.ObjectId) .. "/" .. tostring(want.effect)] = (_worldTime or 0) + 0.5
                local args={Id=mine.ObjectId,DestinationId=enemy.ObjectId,
                    WeaponName=want.weapon,EffectName=want.effect,CoopNetEcho=true}
                thread(function()
                    wait(0.001)
                    if not enemy.IsDead and IsPlaced(enemy.ObjectId) and IsPlaced(mine.ObjectId) then
                        local mark=tostring(enemy.ObjectId).."/"..want.effect
                        Buddy.remoteEffectEcho=Buddy.remoteEffectEcho or {}
                        Buddy.remoteEffectEcho[mark]=(_worldTime or 0)+0.5
                        Buddy.effectEcho[mark]=(_worldTime or 0)+0.5
                        loot.realEffect(args)
                    end
                end)
                local ok,err=true,"queued on game thread"

                NetLog("status: put " .. tostring(want.effect) .. " on " .. want.key ..
                    " " .. tostring(ok) .. " " .. tostring(err))
            end
        end
    end
end
local pumpGuard = { at = {}, handlers = {} }

-- Трасса насоса включается командой: `lua CoopNetPumpTrace(1)`.
--
-- Нужна ровно для одного вопроса: на каком шаге встаёт Lua. Когда насос
-- останавливается, последняя строка «pump: at <шаг>» и есть подвисший шаг —
-- сам он ничего написать уже не сможет. Постоянно её держать нельзя: это
-- два десятка строк лога на каждый вызов насоса.
pumpGuard.trace = false

function CoopNetPumpTrace(on)
    pumpGuard.trace = (on == 1 or on == true)
    NetLog("pump: trace " .. tostring(pumpGuard.trace))
end

pumpGuard.Step = function(name, fn)
    if link.skipStage==name then return end
    link.stage = name
    -- Метка идёт в C++ и в лог не пишется: шагов два десятка на такт, насос
    -- крутится сотни раз в секунду. Метку печатает сам C++ в строке `state`
    -- раз в две секунды - и она переживает зависание Lua, в отличие от любой
    -- записи из самого Lua.
    if NetMark ~= nil then
        NetMark(name)
    end

    local handler = pumpGuard.handlers[name]
    if handler == nil then
        handler = function(failure)
            CoopNetDiagnostic("pump-error", { operation = name, error = failure })
            return failure
        end
        pumpGuard.handlers[name] = handler
    end
    local ok, err = xpcall(fn, handler)
    if ok then
        return
    end

    local now = _worldTime or 0
    local last = pumpGuard.at[name]

    if last == nil or now - last > 10.0 or now < last then
        pumpGuard.at[name] = now
        NetLog("pump: step " .. tostring(name) .. " failed: " .. tostring(err))
    end
end

-- Насос идёт на каждом кадре игры, а кадров под две сотни в секунду. Шагам,
-- которые сторожат состояние (проверить, поставлен ли хук; снять зависшую
-- неуязвимость; поправить список дверей), такая частота не нужна вовсе — они
-- ходят по всем врагам и препятствиям и делают это впустую. Раз в четыре такта
-- достаточно: то же поведение, вчетверо меньше работы движку. Шаги, от которых
-- зависит картинка (позиции, враги, сглаживание), остаются на каждом кадре.
local pumpTick = 0

-- Native NetSend stamps every Lua message with the sending VM's identity.
-- Message counters restart with that VM, even when the receiving room survives.
roomSync.ReadPeerMessage = function()
    while true do
        local message = NetPoll()
        if message == nil then return nil end
        roomSync.localVM = roomSync.localVM or (NetVmIdentity and NetVmIdentity())
        local identity, recipient, payload = string.match(message, "^VS1 ([%w%-]+) ([%w%-%*]+) (.*)$")
        if identity ~= nil then
            roomSync.retiredPeerVMs = roomSync.retiredPeerVMs or {}
            if (recipient == "*" or recipient == roomSync.localVM) and not roomSync.retiredPeerVMs[identity] then
                local previous = roomSync.peerVM
                if identity ~= previous then
                    if previous ~= nil then roomSync.retiredPeerVMs[previous] = true end
                    roomSync.peerVM = identity
                    if previous ~= nil then
                        damageSeen = {}
                        roomSync.peerStandSerial = nil
                        if Role() == "client" then enemyShotSeen = {} end
                        enemyKeyStats.ReplaceHostVM(previous, identity)
                        Buddy.inActions, Buddy.shots, Buddy.replayCharges = nil, nil, nil
                        Buddy.partnerSnapshots, Buddy.partnerBoonVersion, Buddy.PartnerBoons = {}, nil, nil
                        Buddy.hist, Buddy.ownerClock, pendingPartner = {}, nil, nil
                        Buddy.mtx,Buddy.mrx=nil,nil
                        Buddy.motionVisual = nil
                        Buddy.partnerClip, Buddy.partnerHitSerial = nil, nil
                        Buddy.propertySeen, Buddy.propertyQueue, Buddy.propertyLast = {}, {}, {}
                        Buddy.visualSeen, Buddy.visualLast, Buddy.visualQueue, Buddy.clearSeen = {}, {}, {}, {}
                        Buddy.powerQueue = {}
                        if Buddy.powerStats then Buddy.powerStats.seen = {} end
                        Buddy.effectSeen, Buddy.effectQueue = {}, {}
                        Buddy.effectOrderRoom = nil
                        Buddy.ResetPeerCloak()
                        Buddy.ResetAmmoState()
                        loot.ResetGroundState()
                        -- Pending retries were addressed to the retired VM.
                        -- Keep our counter, hero and applied mirror-boon book.
                        Buddy.actionHistory, Buddy.lastActionByWeapon, Buddy.actionByVolley = {}, {}, {}
                        Buddy.outProjectileDeaths, Buddy.projectileHistory, Buddy.powerRequests = {}, {}, {}
                        if Buddy.EndMirrorRam then Buddy.EndMirrorRam("peer VM replaced") end
                        NetLog("session: peer VM replaced; incoming action/effect counters reset")
                    end
                end
                return payload
            end
        elseif roomSync.peerVM == nil and message:sub(1,4) ~= "VS1 " then
            -- Legacy packets remain readable until an identified peer appears.
            return message
        end
        -- Packets from a retired VM (including its ACKs) never touch live state.
    end
end
loot.WatchClips = function()
    if loot.clipsHooked or SetAnimation == nil then
        return
    end

    loot.clipsHooked = true
    loot.realAnim = SetAnimation

    -- Вспышка и тряска - вот чем на самом деле видна реакция большинства врагов.
    --
    -- Клип вздрагивания есть не у всех: у `SimpleMelee` поле `DamagedAnimation`
    -- пустое (замерено на живом враге - `anim=nil` у обеих копий), и `Damage`
    -- ветку `Combat.lua:772` пропускает. Зато `DamagePresentation`
    -- (`CombatPresentation.lua:1453`) всегда зовёт `DoUnitShake` -> `Shake` и
    -- `DoUnitHitFlash` -> `Flash`. По ним и сверяем копии.
    if Flash ~= nil and loot.realFlash == nil then
        loot.realFlash = Flash

        Flash = function(args)
            if args ~= nil and args.Id ~= nil then
                local key = enemyKey[args.Id]

                if key ~= nil then
                    loot.flashes = (loot.flashes or 0) + 1
                    if loot.flashes <= 40 then NetLog("clip: flash " .. tostring(loot.flashes) .. " on " .. key) end
                end
            end

            return loot.realFlash(args)
        end
    end

    if Shake ~= nil and loot.realShake == nil then
        loot.realShake = Shake

        Shake = function(args)
            if args ~= nil and args.Id ~= nil then
                local key = enemyKey[args.Id]

                if key ~= nil then
                    loot.shakes = (loot.shakes or 0) + 1
                    if loot.shakes <= 40 then NetLog("clip: shake " .. tostring(loot.shakes) .. " on " .. key) end
                end
            end

            return loot.realShake(args)
        end
    end

    SetAnimation = function(args)
        if args ~= nil and args.Name ~= nil and args.DestinationId ~= nil then
            local name = tostring(args.Name)
            local mine = MyHero()
            if mine ~= nil and args.DestinationId == mine.ObjectId
                and name == (mine.DamagedAnimation or "ZagreusOnHit") then
                Buddy.hitSerial = (Buddy.hitSerial or 0) + 1
            end

            if string.find(name, "OnHit") ~= nil or string.find(name, "Death") ~= nil then
                local key = enemyKey[args.DestinationId]

                if key ~= nil then
                    loot.clips = (loot.clips or 0) + 1
                    if loot.clips <= 40 then NetLog("clip: " .. tostring(loot.clips) .. " " .. name .. " on " .. key) end
                end
            end
        end

        return loot.realAnim(args)
    end

    -- Звуки попадания и смерти врага - в лог обеих копий.
    --
    -- Их играет `KillPresentation` (`CombatPresentation.lua:3864`,
    -- `victim.DeathSound`) и презентация урона; отдельного «HitSound» у врага
    -- нет. Сверяем по вызову: на один и тот же удар у копий должен прозвучать
    -- один и тот же звук.
    if PlaySound ~= nil and loot.realSound == nil then
        loot.realSound = PlaySound

        PlaySound = function(args)
            if args ~= nil and args.Id ~= nil and args.Name ~= nil then
                local key = enemyKey[args.Id]

                if key ~= nil then
                    loot.sounds = (loot.sounds or 0) + 1
                    if loot.sounds <= 40 then NetLog("sound: " .. tostring(loot.sounds) .. " " .. tostring(args.Name) .. " on " .. key) end

                    -- Звук врага уезжает второй копии.
                    --
                    -- Сам он у неё не сыграет: звук смерти берётся из
                    -- `victim.DeathSound` в `KillPresentation`
                    -- (`CombatPresentation.lua:3864`), а у зеркала эта таблица
                    -- своя и часть звуков запускает оружие, которого у второй
                    -- копии нет. Поэтому хозяин пересказывает.
                    if Role() == "host" and args.CoopNetEcho ~= true then
                        NetSend("W " .. key .. " " .. tostring(args.Name))
                    end
                end
            end

            return loot.realSound(args)
        end
    end

    -- Статусы врага: наложенное хозяином повторяется у второй копии.
    --
    -- Эффект накладывается движковым `ApplyEffectFromWeapon`
    -- (`Combat.lua:1122`, `EnemyAI.lua:2177`), а состояние живёт в
    -- `victim.ActiveEffects[имя]` (`Combat.lua:3466`). По сети раньше не ехало
    -- ничего: урон уходит с меткой `CoopNet`, и все эффекты исходного оружия
    -- терялись - у второй копии враг не горел, не мёрз и не был оглушён.
    if ApplyEffectFromWeapon ~= nil and loot.realEffect == nil then
        loot.realEffect = ApplyEffectFromWeapon

        ApplyEffectFromWeapon = function(args)
            if args ~= nil and args.DestinationId ~= nil and args.EffectName ~= nil then
                local key = enemyKey[args.DestinationId]

                if key ~= nil and Role() == "host" and args.CoopNetEcho ~= true then
                    local own=MyHero()
                    -- Player-owned explicit application was already sent by
                    -- the ordered effect wrapper. Q remains for world/enemy
                    -- sources and the older no-weapon fallback only.
                    local ordered = Buddy.visualHooked and own and args.Id==own.ObjectId
                        and args.WeaponName~=nil
                    if not ordered then
                        local source=own and args.Id==own.ObjectId and "@" or enemyKey[args.Id] or "@"
                        NetSend(string.format("Q %s %s %s %s", key, tostring(args.EffectName),
                            tostring(args.WeaponName or "CoopNet"),source))
                        NetLog("status: told the partner about " .. tostring(args.EffectName) .. " on " .. key)
                    end
                end
            end

            return loot.realEffect(args)
        end
    end

    NetLog("clip: watching hit and death clips")
end

-- Камень броска напарника виден у соседа.
--
-- Камень - личный снаряд бросившего (`loot.personal`): подберёт его только он,
-- на своей копии. А сосед его не видел вовсе: камни зеркала не падают
-- (`Buddy.InstallCastGuard`, иначе свой герой подобрал бы лишний бросок), а
-- выстрелы зеркала во врагов не попадают и в них не застревают. Владелец
-- сообщает, где лёг его камень (`CS`) и что он его поднял (`CG`); сосед
-- ставит на это место пустой объект с той же анимацией `AmmoPack`
-- (`Obstacles/Gameplay.sjson`) - без притяжения и без подбора.
loot.TellStone = function(id, key)
    if loot.CanSendGroundState() then loot.groundScanAt=nil return end
    local at = id ~= nil and GetLocation({ Id = id }) or nil
    if at == nil or type(at.X) ~= "number" then
        return
    end

    loot.stonesSent = loot.stonesSent or {}
    loot.stonesSent[key] = true
    NetSend(string.format("CS %s %d %d", key, math.floor(at.X), math.floor(at.Y)))
end

-- Камень после броска подскакивает и откатывается - точку уточняем, когда он
-- лёг (`OnTouchdown`, `Combat.lua:1726`).
loot.InstallStoneShow = function()
    if loot.stoneHooked or OnTouchdown == nil then
        return
    end
    loot.stoneHooked = true

    OnTouchdown{
        function(triggerArgs)
            local item = triggerArgs ~= nil and triggerArgs.TriggeredByTable or nil
            local id = item ~= nil and item.ObjectId or nil
            local key = id ~= nil and loot.keys[id] or nil
            if key ~= nil and loot.stonesSent ~= nil and loot.stonesSent[key] and not loot.taken[key] then
                loot.TellStone(id, key)
            end
        end
    }

    NetLog("stone: the partner sees my cast stones")
end

loot.OnStone = function(text)
    if loot.OnGroundState(text) then return true end
    if loot.GroundStateIsAuthoritative() and text:match("^C[SG] ") then return true end
    local kind, key, rest = string.match(text, "^(C[SG]) (%S+)(.*)$")
    if kind == nil then
        return false
    end

    local x, y = string.match(rest or "", "^ (-?%d+) (-?%d+)$")
    loot.stoneQueue = loot.stoneQueue or {}
    loot.stoneQueue[#loot.stoneQueue + 1] = { kind = kind, key = key, x = tonumber(x), y = tonumber(y) }
    return true
end

-- В игровом потоке: в потоке приёма работа с игрой вешает Lua.
loot.ShowStone = function()
    if loot.GroundStateIsAuthoritative() then loot.stoneQueue={} return end
    local queue = loot.stoneQueue
    if queue == nil or #queue == 0 or CurrentRun == nil then
        return
    end
    loot.stoneQueue = {}

    -- Пустые объекты уходят вместе с картой - таблица на комнату.
    if loot.stonesRoom ~= CurrentRun.CurrentRoom then
        loot.stonesRoom = CurrentRun.CurrentRoom
        loot.stones = {}
    end
    loot.stones = loot.stones or {}

    for _, s in ipairs(queue) do
        local old = loot.stones[s.key]
        if old ~= nil then
            pcall(Destroy, { Id = old })
            loot.stones[s.key] = nil
        end

        local here = string.find(s.key, "/" .. tostring(CurrentRoomName()) .. "/", 1, true) ~= nil
        if s.kind == "CS" and here and s.x ~= nil and s.y ~= nil then
            local ok, vid = pcall(SpawnObstacle, { Name = "BlankObstacle", Group = "Standing", LocationX = s.x, LocationY = s.y })
            if ok and vid ~= nil and vid ~= 0 then
                pcall(SetAnimation, { Name = "AmmoPack", DestinationId = vid, OffsetZ = 60 })
                loot.stones[s.key] = vid
            end
            loot.stonesShown = (loot.stonesShown or 0) + 1
            NetLog("stone: the partner's " .. s.key .. " shown at " .. s.x .. "," .. s.y .. " as " .. tostring(vid) ..
                " ok=" .. tostring(ok) .. " (" .. loot.stonesShown .. ")")
        elseif s.kind == "CG" and old ~= nil then
            NetLog("stone: the partner took " .. s.key .. ", removed here")
        end
    end
end

-- Звук от хозяина: играем его на своём враге.
loot.OnSound = function(text)
    -- Имя звука берётся до конца строки: в нём есть пробелы.
    --
    -- Замерено: хозяин сыграл `/SFX/Enemy Sounds/Minotaur/EmoteDying`, а вторая
    -- копия не сыграла ничего - шаблон `(%S+)` обрывался на «Enemy» и вся
    -- строка не совпадала.
    local key, name = string.match(text, "^W (%S+) (.+)$")
    if key == nil then
        return false
    end

    if Role() ~= "client" then
        return true
    end

    loot.toPlay = loot.toPlay or {}
    loot.toPlay[#loot.toPlay + 1] = { key = key, name = name }
    return true
end

-- Статус от хозяина: накладываем такой же у себя.
loot.OnStatus = function(text)
    local key,effect,weapon,source=string.match(text,"^Q (%S+) (%S+) (%S+) (%S+)$")
    if key==nil then key,effect,weapon=string.match(text,"^Q (%S+) (%S+) (%S+)$") source="@" end
    if key == nil then
        return false
    end

    if Role() ~= "client" then
        return true
    end

    loot.status = loot.status or {}
    loot.status[#loot.status + 1] = { key = key, effect = effect, weapon = weapon,source=source }
    return true
end

function link:debugEntities() return enemyByKey end

-- Install callbacks before SetupEnemyObject runs in the next map.
function link:install()
  local step=pumpGuard.Step
  local save=Save
  if save then
    Save=function(...)
      local run=CurrentRun
      local peer=run and rawget(run,"Hero2")
      if not peer or peer.ObjectId~=Buddy.Id then return save(...) end
      run.Hero2=nil
      local result=table.pack(pcall(save,...))
      run.Hero2=peer
      if not result[1] then error(result[2],0) end
      return table.unpack(result,2,result.n)
    end
  end
  for _,name in ipairs({"InstallPowerRelay","InstallVisualRelay","InstallEffectRelay","InstallAssistUnits",
      "InstallRamRelay","InstallShotRelay","InstallEnemyTargeting","InstallMirrorFireGuard",
      "InstallDashOwnership","InstallTraitOwnership","InstallCastGuard","InstallAmmoState",
      "InstallHeroPick","InstallGunBombs"}) do step(name,Buddy[name]) end
  step("enemy keys",InstallEnemyKeys)
  step("AI gate",enemyKeyStats.InstallAIGate)
  step("effects",enemyKeyStats.InstallEffectGuard)
  step("enemy fire",InstallEnemyShotRelay)
  step("damage",InstallDamageRelay)
  step("encounters",encounterState.Install)
  step("boss",roomSync.InstallWorld)
  step("fuses",roomSync.InstallFuseAuthority)
  step("traps",roomSync.InstallTraps)
  step("clips",loot.WatchClips)
  step("stones",loot.InstallStoneShow)
  step("stone inventory",loot.InstallStones)
end

function loot.InstallStones()
  if loot.hooked or not CreateConsumableItemFromData or not PurchaseConsumableItem then return end
  loot.hooked=true
  local create,take=CreateConsumableItemFromData,PurchaseConsumableItem
  CreateConsumableItemFromData=function(id,item,...)
    local made=create(id,item,...)
    local built=made or item
    if id and built and (built.Name=="AmmoPack" or built.AddAmmo) then
      loot.made=loot.made+1
      local key="own/"..CurrentRoomName().."/AmmoPack/"..loot.made
      loot.keys[id],loot.byKey[key]=key,built
      loot.TellStone(id,key)
    end
    return made
  end
  PurchaseConsumableItem=function(run,item,...)
    local key=item and loot.keys[item.ObjectId]
    if key and not loot.taken[key] then
      loot.taken[key]=true
      if loot.stonesSent and loot.stonesSent[key] then
        loot.stonesSent[key]=nil
        NetSend("CG "..key)
      end
      loot.groundScanAt=nil
    end
    return take(run,item,...)
  end
end

function link:scale(e)
  if e.DamageType~="Enemy" or e.IsDead or e.IsNeutral or e.IsNPC or e.IsFriendly
      or e.IsTrap or e.ToggleTrap or e.AlwaysTraitor or e.HCTrainingProxy
      or e.Name=="GunBombUnit" or (e.Name or ""):match("^Training")
      or (e.RequiredKill==false and not e.IsBoss) or (e.Health or 0)<=0
      or (e.MaxHealth or 0)<=0 or sync.scaledEnemies[e] then return end
  sync.scaledEnemies[e]=true
  local maximum=math.floor(e.MaxHealth*1.5+0.5)
  e.Health=math.max(1,math.floor(maximum*math.min(1,e.Health/e.MaxHealth)+0.5))
  e.MaxHealth=maximum
end

-- Late join: reuse native objects without invoking SetupEnemyObject twice.
function link:adopt()
  local used={}
  for _,e in ipairs(enemyWaiting) do used[e]=true end
  for id,e in pairs(ActiveEnemies or {}) do
    if not enemyKey[id] and not used[e] and e.DamageType=="Enemy" and not e.IsDead
        and e.Name and e.Name~="GunBombUnit" and not e.HCTrainingProxy and e.ObjectId==id and IsPlaced(id) then
      if Role()=="host" then
        self:scale(e)
        local n=1
        local prefix=CurrentRoomName().."/"..e.Name.."/"
        while enemyByKey[prefix..n] do n=n+1 end
        local key=prefix..n
        enemyKey[id],enemyByKey[key]=key,e
        local at=GetLocation({Id=id})
        NetSend(string.format("S %s %s %d %d %d %d",key,e.Name,math.floor(at.X),math.floor(at.Y),
          math.floor(e.Health or 0),math.floor(e.MaxHealth or 0)))
      else
        enemyWaiting[#enemyWaiting+1]=e
      end
    end
  end
end

local function receive(message)
  if Buddy.OnGunBombs(message) or roomSync.OnBossAuthority(message) or roomSync.OnWorld(message)
      or OnPartnerMessage(message) or OnDamageMessage(message) or loot.OnStatus(message)
      or loot.OnSound(message) or OnAttackMessage(message) or Buddy.OnWeapon(message)
      or Buddy.OnPower(message) or Buddy.OnBoons(message) or Buddy.OnEffectMessage(message)
      or loot.OnStone(message) or Buddy.OnAssistUnit(message) or Buddy.OnRamComplete(message)
      or Buddy.OnAim(message) then return end
  if Role()=="client" then
    if enemyKeyStats.OnLevel(message) or OnEnemyMessage(message) or OnDeathMessage(message)
        or enemyKeyStats.OnRoster(message) or OnEnemySpawnMessage(message) or OnEncounterMessage(message)
        or encounterState.OnOver(message) or roomSync.OnTraps(message) or roomSync.OnFuse(message)
        or OnSpawnCountMessage(message) or OnEnemyShotMessage(message) then return end
  end
end

local function Pump()
  local step=pumpGuard.Step
  local now=_worldTime or 0
  step("EnsureOurBuddy",Buddy.Ensure)
  -- Keep burst processing bounded. Preserve each owner's timestamp even
  -- when multiple poses arrive in a single reliable event.
  for n=1,24 do
    local message=roomSync.ReadPeerMessage()
    if not message then break end
    local ok,err=pcall(receive,message)
    if not ok then NetLog("receive failed "..tostring(err)) end
    if pendingPartner then
      local text=pendingPartner
      pendingPartner=nil
      local mate=CurrentRun and rawget(CurrentRun,"Hero2")
      if mate and CurrentRun.Hero and mate.ObjectId~=CurrentRun.Hero.ObjectId then
        local applied,why=pcall(ApplyPartnerMessage,text)
        if not applied then NetLog("pose failed "..tostring(why)) end
      end
    end
  end
  if link.pos>#link.inbox then
    link.inbox,link.pos={},1
  elseif link.pos>128 then
    local rest={}
    for k=link.pos,#link.inbox do rest[#rest+1]=link.inbox[k] end
    link.inbox,link.pos=rest,1
  end
  step("Buddy.PumpPeerCloak",Buddy.PumpPeerCloak)
  step("roomSync.PumpWorld",roomSync.PumpWorld)
  step("retire",enemyKeyStats.PumpAuthorityRetirements)
  step("boss",roomSync.PumpBossAuthority)
  step("bombs",Buddy.PumpGunBombs)
  step("keys",TakeQueuedEnemyKeys)
  step("spawn",enemyKeyStats.Drain)
  step("kills",enemyKeyStats.DoKills)
  step("enemy shots",enemyKeyStats.PumpEnemyShots)
  step("cull",enemyKeyStats.CullUnkeyed)
  step("fuses",roomSync.PumpFuses)
  step("traps",roomSync.DoTraps)
  step("effects",loot.Pump)
  step("motion",Buddy.MotionTick)
  if now-lastAt.stream>=STREAM_EVERY or now<lastAt.stream or Buddy.OwnHealthChanged() then
    lastAt.stream=now
    step("pose",StreamOwnHero)
  end
  if now-lastAt.enemies>=ENEMIES_EVERY or now<lastAt.enemies then
    lastAt.enemies=now
    step("enemies",StreamEnemies)
    step("roster",enemyKeyStats.SendRoster)
  end
  step("combat",Buddy.PumpCombatQueues)
  step("attack",Buddy.Attack)
step("visual fallback",Buddy.TickWatch)
  step("boon effects",Buddy.PumpEffects)
  step("visuals",Buddy.PumpVisuals)
  step("ground",loot.PumpGroundState)
  step("stones",loot.ShowStone)
  step("ammo",Buddy.PumpAmmoState)
  step("show",ShowEnemies)
  step("smooth",SmoothBodies)
  if now-lastAt.camera>=CAMERA_EVERY or now<lastAt.camera then
    lastAt.camera=now
    step("assist",Buddy.PumpAssistUnits)
    step("death weapons",Buddy.PumpWorldDeathWeapons)
    step("environment",enemyKeyStats.SendLevel)
    step("wipe",enemyKeyStats.WipeShots)
    step("traps out",roomSync.TellTraps)
    step("encounter",encounterState.Failsafe)
  end
  if now-lastAt.zoom>=ZOOM_EVERY or now<lastAt.zoom then
    lastAt.zoom=now
    step("weapon",Buddy.SendWeapon)
    step("boons",Buddy.SendBoons)
    step("mirror",Buddy.ApplyBoons)
    step("walk",Buddy.StepAside)
  end
end


  function link:reset()
pcall(Buddy.ResetWatch);pcall(Buddy.ClearHitFx,true)
    self.skipStage,self.stage,self.runner=nil,nil,nil
    self.out,self.inbox,self.pos,self.nextSend={},{},1,nil
    local hero=CurrentRun and rawget(CurrentRun,"Hero2")
    if Buddy.Id and hero and hero.ObjectId==Buddy.Id then
      if CurrentRun.CurrentRoom==Buddy.Room and GetName({Id=Buddy.Id})=="_PlayerUnit"
          and CurrentRun.Hero~=hero then
        Buddy.EndMirrorRam("HC transition")
        outlined.Remove("HC transition")
        Destroy({Id=Buddy.Id})
      end
      CurrentRun.Hero2=nil
    end
    Buddy.Id,Buddy.Room,Buddy.Marker,Buddy.leaving=nil,nil,nil,nil
    Buddy.LastTry,Buddy.asideDone,Buddy.hist,Buddy.ownerClock=-3,nil,{},nil
    Buddy.mtx,Buddy.mrx=nil,nil
    Buddy.motionVisual = nil
    Buddy.charges,Buddy.shots,Buddy.replayCharges,Buddy.propertyQueue,Buddy.powerQueue={},nil,nil,{},{}
    Buddy.visualQueue,Buddy.effectQueue={}, {}
if CurrentDeathAreaRoom or room() == "RoomPreRun" then
  Buddy.weaponCache = nil
  Buddy.mineAspect = nil
  Buddy.partnerAspect = nil
end
    Buddy.SentWeapon,Buddy.SentBoonSignature=nil,nil
    Buddy.ResetAmmoState()
    loot.ResetGroundState()
    loot.stoneQueue,loot.status,loot.toPlay={},{},{}
    loot.sounds,loot.played=0,0
    enemyKeyStats.orders,enemyKeyStats.cull,enemyKeyStats.toKill={},{},{}
    enemyKeyStats.toHurt,enemyKeyStats.unmatched,enemyKeyStats.shotQueue={},{},{}
    Buddy.assistQueue,Buddy.inActions,Buddy.actionHistory={},nil,{}
    enemyShotSeen,damageSeen,pendingPartner={},{},nil
    for id in pairs(bodyTrack) do bodyTrack[id]=nil end
    for id in pairs(bodyMarker) do bodyMarker[id],bodyOrder[id]=nil,nil end
    ForgetEnemies()
    self.token,self.map=nil,nil
  end
  function link:frame(now)
    local peer
    if net:isConnected() and net:confirmedCount()==2 then
      for pid,p in pairs(net:players()) do
        if pid~=net:peerId() and p.connected~=false and p.confirmed then peer=pid end
      end
    end
    local sid=tostring(net:sessionId())
    if self.peer~=peer or self.session~=sid then
      if self.online then self:reset() end
      self.peer,self.online,self.session,self.last=peer,peer~=nil,sid,0
      self.vm="hc"..tostring(net:peerId()).."-"..sid.."-"..tostring(math.floor(now))
      roomSync.localVM,roomSync.peerVM,roomSync.retiredPeerVMs=self.vm,nil,{}
      if self.online then log("paired "..role().." sid="..sid) end
    end
    if not self.online then return end
if CurrentDeathAreaRoom or room() == "RoomPreRun" then
  Buddy.weaponCache = nil
  Buddy.mineAspect = nil
  Buddy.partnerAspect = nil
end
    if not self.installed then
      if not SetupEnemyObject or not DamageEnemy or not OnWeaponFired then return end
      self:install()
      self.installed=true
      log("combat hooks installed")
    end
    if rt.phase~="ready" or not rt.inMap then return end
    local i=instance()
    if not i then return end
    if self.token and self.token~=i.token then self:reset() end
    if not self.token then
      self.token,self.map=i.token,i.room
      log("active "..i.room.." "..i.token)
      self:adopt()
    end
    -- Never resume a suspended replay callback as the game's update coroutine.
    -- Only the dedicated replay coroutine carries the Lua instruction limit.
    local hero=CurrentRun and CurrentRun.Hero
    if hero and hero.ObjectId and Buddy.Id==hero.ObjectId then
      if not self.aliasWarn then log("ERROR local hero is mirror; skipping replay") end
      self.aliasWarn=true
      return
    end
    self.aliasWarn=nil
    if not self.runner then
      self.runner=coroutine.create(function()
        while true do
          self.stage="receive"
          Pump()
          coroutine.yield(self)
        end
      end)
    end
    local runner=self.runner
    local hook=debug and debug.sethook
    if hook then
      local count=0
      pcall(hook,runner,function()
        count=count+1
        if count>=12 then
          coroutine.yield()
        end
      end,"",100000)
    end
    local ok,result=coroutine.resume(runner)
    if hook then pcall(hook,runner) end
    if not ok or result~=self then
      self.runner=nil
      self.skipStage=self.stage
      log("ERROR replay suspended at "..tostring(self.stage).." "..tostring(result))
      self:flush(now)
      return
    end
    self:flush(now)
  end
  function link:close()
    self:reset()
    self.online=false
  end
  return link
end
