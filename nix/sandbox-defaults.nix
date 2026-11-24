# Game defaults for every SandboxSettings.ini key, from the official sample
# (DFJacob/AbioticFactorDedicatedServer, SandboxSettings.ini) and the
# Sandbox Options wiki page. The module renders these merged with
# services.abiotic-factor.sandboxSettings, so the server always gets a
# complete file. nix/tests/eval.nix checks this matches
# SandboxSettings.ini.example.
{
  AllowCharacterReset = true;
  AllowIronMode = true;
  AllowLocalOnlyMods = true;
  AllowPagers = true;
  AllowRecipeSharing = true;
  AllowTransmog = true;
  ApocalypticAbilities = false;
  BaseInventorySize = 12;
  BonusPerkPoints = 0;
  BridgeSupports = 2;
  ContinenceSpeedMultiplier = 1.0;
  DamageToAlliesMultiplier = 0.5;
  DayNightCycleSpeedMultiplier = 1.0;
  DayNightCycleState = 0;
  DeathPenalties = 1;
  DetectionSpeedMultiplier = 1.0;
  DisableResearchMinigame = false;
  DurabilityLossOnDeathMultiplier = 0.1;
  EnemyAccuracy = 2;
  EnemyDeployableDamageMultiplier = 1.0;
  EnemyHealthMultiplier = 1.0;
  EnemyPlayerDamageMultiplier = 1.0;
  EnemySpawnRate = 1.0;
  FatigueSpeedMultiplier = 1.0;
  FirstTimeStartingWeapon = 0;
  FoodSpoilSpeedMultiplier = 1.0;
  GameDifficulty = 1;
  HardcoreMode = false;
  HomeWorlds = true;
  HostAccessPlayerCorpses = true;
  HungerSpeedMultiplier = 1.0;
  InvisibleRadiation = false;
  ItemDurabilityMultiplier = 1.0;
  ItemStackSizeMultiplier = 1.0;
  ItemWeightMultiplier = 1.0;
  LootRespawnEnabled = false;
  MaximizeEnemySpawns = false;
  PlayerFurnitureDestruction = false;
  PlayerXPGainMultiplier = 1.0;
  PowerSocketsOffAtNight = true;
  RadiationDealsDamage = false;
  RefrigerationEffectivenessMultiplier = 1.0;
  ShowDeathMessages = true;
  SinkRefillRate = 1.0;
  StorageByTag = true;
  StructuralSupportLimit = 5;
  TaintedSinkWater = false;
  ThirstSpeedMultiplier = 1.0;
  WeatherFrequency = 3;
}
