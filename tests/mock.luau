-- Minimal stand-ins for the Roblox API used by LagCompensation.luau (axis-aligned parts only).
local NOW = 1798400000.0
local V={__type="Vector3"} V.__index=function(s,k) if k=="Magnitude" then return math.sqrt(s.X*s.X+s.Y*s.Y+s.Z*s.Z) elseif k=="Unit" then local m=math.sqrt(s.X*s.X+s.Y*s.Y+s.Z*s.Z) return V.n(s.X/m,s.Y/m,s.Z/m) end end
function V.n(x,y,z) return setmetatable({X=x or 0,Y=y or 0,Z=z or 0},V) end
V.__add=function(a,b) return V.n(a.X+b.X,a.Y+b.Y,a.Z+b.Z) end
V.__sub=function(a,b) return V.n(a.X-b.X,a.Y-b.Y,a.Z-b.Z) end
V.__mul=function(a,b) if type(b)=="number" then return V.n(a.X*b,a.Y*b,a.Z*b) else return V.n(b.X*a,b.Y*a,b.Z*a) end end
local Vector3={new=V.n}
-- luau-web typeof() reports tables; emulate Roblox typeof(Vector3) via __type
local _typeof=typeof
function typeof(v)
	if type(v)=="table" then local mt=getmetatable(v) if mt and mt.__type then return mt.__type end end
	return _typeof(v)
end
local C={} C.__index=C
local function cf(p) return setmetatable({Position=p},C) end
function C:PointToObjectSpace(p) return p-self.Position end
function C:VectorToObjectSpace(v) return v end
function C:Lerp(o,a) return cf(self.Position+(o.Position-self.Position)*a) end
local Color3={new=function() return {} end}
local I={} I.__index=I
function I:IsA(c) if c=="Instance" then return true end if c=="BasePart" then return self.Class=="Part" end return self.Class==c end
function I:GetDescendants() local r={} local function w(o) for _,c in o.kids do table.insert(r,c) w(c) end end w(self) return r end
function I:FindFirstChildOfClass(c) for _,k in self.kids do if k.Class==c then return k end end return nil end
function I:Destroy()
	if self.Parent and self.Parent.DescendantRemoving then self.Parent.DescendantRemoving:Fire(self) end
	self.AncestryChanged:Fire(self, nil)
	for _,d in self:GetDescendants() do d.Parent=nil end
	self.Parent=nil
	self.kids={}
end
local function signal()
	local s={listeners={}}
	function s:Connect(fn) table.insert(self.listeners,fn) return {Disconnect=function() end} end
	function s:Fire(...) for _,fn in self.listeners do fn(...) end end
	return s
end
local function new(class,name,parent)
	local o=setmetatable({Class=class,Name=name,Parent=parent,kids={},CanQuery=true,DescendantAdded=signal(),DescendantRemoving=signal(),AncestryChanged=signal()},I)
	if parent and parent.kids then table.insert(parent.kids,o) parent.DescendantAdded:Fire(o) end
	return o
end
local function part(name,parent,pos,size) local p=new("Part",name,parent) p.CFrame=cf(pos) p.Size=size or V.n(2,2,1) return p end
local WALLS={}
local wsroot=new("Workspace","Workspace",nil)
local workspace=wsroot
rawset(wsroot,"GetServerTimeNow",function() return NOW end)
rawset(wsroot,"FindFirstChild",function() return nil end)
rawset(wsroot,"Raycast",function(_,from,delta,params)
  for _,w in WALLS do
    local ex=false for _,f in params.FilterDescendantsInstances do if f==w then ex=true end end
    if not ex then
      local t0,t1=-math.huge,math.huge
      for _,a in {"X","Y","Z"} do local o,d,c,h=from[a],delta[a],w.CFrame.Position[a],w.Size[a]/2
        if math.abs(d)<1e-12 then if math.abs(o-c)>h then t0=math.huge end
        else local x,y=(c-h-o)/d,(c+h-o)/d t0=math.max(t0,math.min(x,y)) t1=math.min(t1,math.max(x,y)) end end
      if t0<=t1 and t0>=0 and t0<=1 then return w end -- origin inside => not detected, as in Roblox
    end end return nil end)
local PLAYERS={}
local PS={GetPlayers=function() return PLAYERS end, PlayerRemoving=signal()}
local game={GetService=function(_,n) if n=="Players" then return PS end return {AddItem=function() end} end}
local RaycastParams={new=function() return {} end}
local Enum={RaycastFilterType={Exclude=1},Material={SmoothPlastic=1}}
local function warn(...) print("WARN",...) end
local function player(name,pos,ping) local p=new("Player",name,nil) p.ping=ping or 0.05
  p.GetNetworkPing=function(s) return s.ping end
  local ch=new("Model",name,wsroot) p.Character=ch local h=new("Humanoid","Humanoid",ch) h.Health=100
  part("HumanoidRootPart",ch,pos) part("Head",ch,pos+V.n(0,1.5,0),V.n(1,1,1)) table.insert(PLAYERS,p) return p end
local function moveto(p,pos) for _,k in p.Character.kids do if k.Name=="HumanoidRootPart" then k.CFrame=cf(pos) elseif k.Name=="Head" then k.CFrame=cf(pos+V.n(0,1.5,0)) end end end
local function reset(m) m.history={} m.list={} table.clear(PLAYERS) table.clear(WALLS) end
local function run(m,n,hz,f) for i=1,n do NOW+=1/hz if f then f(i) end m.Run() end end
