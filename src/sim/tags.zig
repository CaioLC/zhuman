//! Tag definitions (zero-sized marker types).
//!
//! WARNING: only `pub const <Name> = struct {};` type declarations may
//! live in this file. The ECS world enumerates every public decl here
//! at comptime and generates one SparseSet per type. Any non-type decl
//! will fail compilation.

pub const Player = struct {};
pub const Dead = struct {};

// What an owned record's entity is, beside the record's own tag: a good or a building.
pub const Good = struct {};
pub const Building = struct {};

// What a definition's `.attr` marks an owned good as (`assets/roster/goods.zon`).
pub const Consumable = struct {};

// The goods: one tag per record in `assets/roster/goods.zon`, named for its `.name`, in the
// file's order.

// Food
pub const Berries = struct {};
pub const Eggs = struct {};
pub const Meat = struct {};
pub const Fish = struct {};
pub const Milk = struct {};
pub const Cheese = struct {};
pub const Corn = struct {};
pub const Flour = struct {};
pub const Bread = struct {};

// Fiber and timber
pub const Sticks = struct {};
pub const Wood = struct {};
pub const Plank = struct {};
pub const Flax = struct {};
pub const Cotton = struct {};
pub const Wool = struct {};
pub const Cloth = struct {};
pub const Leather = struct {};
pub const Rope = struct {};
pub const Glue = struct {};

// Energy
pub const Charcoal = struct {};
pub const Coal = struct {};
pub const Oil = struct {};
pub const Gas = struct {};
pub const Uranium = struct {};

// Metals
pub const IronOre = struct {};
pub const Iron = struct {};
pub const CopperOre = struct {};
pub const Copper = struct {};
pub const AluminumOre = struct {};
pub const Aluminum = struct {};
pub const LithiumOre = struct {};
pub const Lithium = struct {};
pub const GoldOre = struct {};
pub const Gold = struct {};

// Minerals
pub const Clay = struct {};
pub const Stone = struct {};
pub const Sand = struct {};
pub const Gravel = struct {};
pub const Salt = struct {};
pub const FertilizerRock = struct {};
pub const Brick = struct {};
pub const Cement = struct {};
pub const Pottery = struct {};
pub const Glass = struct {};

// Water
pub const Water = struct {};

// Capital goods
pub const Shovel = struct {};
pub const Cookpot = struct {};
pub const Sandals = struct {};
pub const FishingRod = struct {};
pub const FishingNet = struct {};
pub const Spear = struct {};
pub const Hatchet = struct {};
pub const WorkGloves = struct {};
pub const Firepit = struct {};
pub const PickAxe = struct {};
pub const GoldPan = struct {};
pub const CarryingYoke = struct {};
pub const RopeBag = struct {};
pub const LeafBed = struct {};
pub const WorkClothes = struct {};
pub const RailCart = struct {};

// The buildings: one tag per building in `assets/roster/goods.zon`, named for its `.name`, in
// the file's order.
pub const Shack = struct {};
pub const RootCellar = struct {};
pub const FarmBed = struct {};
pub const Coop = struct {};
pub const Barn = struct {};
pub const WireSnares = struct {};
pub const Shelter = struct {};
pub const ToolShop = struct {};
pub const Kiln = struct {};
pub const CarpenterBench = struct {};
pub const Forge = struct {};
pub const CharcoalKiln = struct {};
pub const WaterCistern = struct {};
pub const Ropewalk = struct {};
pub const Granary = struct {};
pub const IrrigationPump = struct {};
pub const GrainMill = struct {};
pub const SteamEngine = struct {};
pub const BrickPress = struct {};
pub const Bathhouse = struct {};
pub const Smokehouse = struct {};
pub const SawPit = struct {};
pub const TimberWall = struct {};
pub const LimeKiln = struct {};
pub const WeaverFrame = struct {};
pub const BakeryOven = struct {};
pub const Apiary = struct {};
pub const Tannery = struct {};
pub const SailLoft = struct {};
pub const Waterwheel = struct {};
pub const CanalLock = struct {};
pub const Warehouse = struct {};
pub const PrintingPress = struct {};
pub const StreetLamp = struct {};
pub const Brewery = struct {};
pub const Foundry = struct {};
pub const MachineShop = struct {};
pub const TelegraphStation = struct {};
pub const PumpHouse = struct {};
pub const ColdStore = struct {};
pub const AssemblyHall = struct {};
