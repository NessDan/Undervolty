using System;
using System.Collections.Generic;

namespace Undervolty.App
{
    public sealed class HardwareInfo
    {
        public string CpuName { get; set; }
        public string CodeName { get; set; }
        public string Cpuid { get; set; }
        public string ArchGeneration { get; set; }
        public bool IsX3d { get; set; }
        public int Ccds { get; set; }
        public int PhysicalCores { get; set; }
        public int LogicalThreads { get; set; }
        public string MbVendor { get; set; }
        public string MbName { get; set; }
        public string BiosVersion { get; set; }
        public string AgesaVersion { get; set; }
        public double EffectiveMaxTempC { get; set; }
        public int CoMax { get; set; }
        public double BclkMhz { get; set; }
        public int InitialFmaxMhz { get; set; }
        public int TruePeakFmaxMhz { get; set; }
        public int FusedPowerLimitW { get; set; }
        public int ConfiguredPowerLimitW { get; set; }
        public int ConfiguredTempLimitC { get; set; }
        public bool? HasNonZeroInitialCo { get; set; }
        public double MclkMhz { get; set; }
        public double UclkMhz { get; set; }
        public double FclkMhz { get; set; }
        public double VddcrSocV { get; set; }
        public string UclkMode { get; set; }
        public bool? ExpoActive { get; set; }
        public bool CurveShaperSupported { get; set; }
        public bool CurveShaperHasNonZero { get; set; }
        public int DimmCount { get; set; }
        public int TotalRamGb { get; set; }
        public int RamSpeedMts { get; set; }
        public bool IsDualRankRam { get; set; }

        public HardwareInfo()
        {
            CpuName = "AMD Ryzen AM5";
            CodeName = "AM5";
            Cpuid = string.Empty;
            ArchGeneration = string.Empty;
            Ccds = 1;
            PhysicalCores = 0;
            LogicalThreads = 0;
            MbVendor = string.Empty;
            MbName = "AM5 Motherboard";
            BiosVersion = string.Empty;
            AgesaVersion = string.Empty;
            EffectiveMaxTempC = 92.0;
            CoMax = 5;
            BclkMhz = 100.0;
            InitialFmaxMhz = 0;
            TruePeakFmaxMhz = 0;
            FusedPowerLimitW = 0;
            ConfiguredPowerLimitW = 0;
            ConfiguredTempLimitC = 0;
            UclkMode = string.Empty;
        }
    }

    public sealed class CoreRecord
    {
        public int LogicalCore { get; set; }
        public int Ccd { get; set; }
        public string CcdLabel { get; set; }
        public int PhysicalSlot { get; set; }
        public int CppcPerfRank { get; set; }
        public int? RoughLimit { get; set; }
        public int? PerfKnee { get; set; }
        public int? DeepIsolatedLimit { get; set; }
        public int? CombinedLimit { get; set; }
        public int DiscoveredFinalCo { get; set; }
        public int UserAdjustCo { get; set; }
        public int FinalRecommendedCo { get; set; }
        public bool HasVerifiedCo { get; set; }
        public int HardCrashes { get; set; }
        public int SoftErrors { get; set; }
        public int? LastFailedStageIdx { get; set; }

        public CoreRecord()
        {
            CcdLabel = "CCD 0";
        }
    }

    public sealed class PboEnvelopeInfo
    {
        public string Mode { get; set; }
        public int? Ppt { get; set; }
        public int? Tdc { get; set; }
        public int? Edc { get; set; }
        public int? FmaxMhz { get; set; }
        public bool FmaxSteppedDown { get; set; }

        public PboEnvelopeInfo()
        {
            Mode = "BIOS_Current";
        }
    }

    public sealed class RunProgressInfo
    {
        public int PhaseIndex { get; set; }
        public int TotalPhases { get; set; }
        public double PercentComplete { get; set; }
        public double? EstimatedRemainingMin { get; set; }
        public string EtaText { get; set; }
        public string ActiveStageLabel { get; set; }

        public RunProgressInfo()
        {
            TotalPhases = 8;
            EtaText = "Ready";
            ActiveStageLabel = "Idle";
        }
    }

    public sealed class SiliconLotteryInfo
    {
        public string Tier { get; set; }
        public double? TopPercent { get; set; }
        public double? Percentile { get; set; }
        public double? YourAvgCo { get; set; }
        public bool IsEclkOverclock { get; set; }
        public double? BclkMhz { get; set; }
        public double? Equiv100AvgCo { get; set; }
        public string CohortLabel { get; set; }
        public string CohortType { get; set; }
        public int? SampleSize { get; set; }
        public string Source { get; set; }
        public string ComputedUtc { get; set; }
        public string TelemetrySyncedUtc { get; set; }
        public string Summary { get; set; }

        public SiliconLotteryInfo()
        {
            Tier = string.Empty;
            CohortLabel = string.Empty;
            CohortType = string.Empty;
            Source = string.Empty;
            ComputedUtc = string.Empty;
            TelemetrySyncedUtc = string.Empty;
            Summary = string.Empty;
        }
    }

    public sealed class SiliconLotterySyncResult
    {
        public bool Ok { get; set; }
        public bool Sent { get; set; }
        public string Reason { get; set; }
        public string Error { get; set; }
        public SiliconLotteryInfo SiliconLottery { get; set; }
        public Dictionary<string, object> Payload { get; set; }
        public bool StateUpdated { get; set; }
        public bool ProfileUpdated { get; set; }

        public SiliconLotterySyncResult()
        {
            Reason = string.Empty;
            Error = string.Empty;
        }
    }

    public sealed class GpuProfileImportResult
    {
        public bool Ok { get; set; }
        public int ImportedCount { get; set; }
        public int SkippedCount { get; set; }
        public string TargetDir { get; set; }
        public List<string> ImportedFiles { get; set; }
        public List<string> Errors { get; set; }

        public GpuProfileImportResult()
        {
            Ok = true;
            TargetDir = string.Empty;
            ImportedFiles = new List<string>();
            Errors = new List<string>();
        }
    }

    public sealed class UiPreferences
    {
        public const string CloseActionAsk = "Ask";
        public const string CloseActionExitResetCo = "ExitResetCo";
        public const string CloseActionExitKeepCo = "ExitKeepCo";
        public const string CloseActionMinimizeToTray = "MinimizeToTray";
        public const string ExperienceModeSimple = "Simple";
        public const string ExperienceModeExpert = "Expert";

        public bool MinimizeToTray { get; set; }
        public string CloseAction { get; set; }
        public string ExperienceMode { get; set; }
        public bool OnboardingDismissed { get; set; }
        public string OnboardingDismissedCpuKey { get; set; }
        public bool IgnoreThermalPptCapOnApply { get; set; }

        public UiPreferences()
        {
            MinimizeToTray = false;
            CloseAction = CloseActionMinimizeToTray;
            ExperienceMode = ExperienceModeSimple;
            OnboardingDismissed = false;
            OnboardingDismissedCpuKey = string.Empty;
            IgnoreThermalPptCapOnApply = false;
        }
    }

    public sealed class UndervoltyState
    {
        public bool HasState { get; set; }
        public bool IsSampleShowcase { get; set; }
        public bool IsSimulated { get; set; }
        public string Status { get; set; }
        public string ProfileName { get; set; }
        public string UpgradedFromProfile { get; set; }
        public string CurrentPhase { get; set; }
        public string StartedUtc { get; set; }
        public string UpdatedUtc { get; set; }
        public string CompletedUtc { get; set; }
        public string AttemptStartedUtc { get; set; }
        public string AbortReason { get; set; }
        public string AbortCategory { get; set; }
        public string PauseReason { get; set; }
        public int SafetyBufferCo { get; set; }
        public int UserSafetyAddCo { get; set; }
        public double SoakHours { get; set; }
        public double ElapsedSeconds { get; set; }
        public int TotalHardCrashes { get; set; }
        public int AllCoreHardCrashes { get; set; }
        public double? AllCoreOpsPerSec { get; set; }
        public double? YcMultiSec { get; set; }
        public double? PeakTempC { get; set; }
        public string SiliconVector { get; set; }
        public string CoSummary { get; set; }
        public string ActiveProfileId { get; set; }
        public string ActiveProfileName { get; set; }
        public bool CurveShaperTuned { get; set; }
        public string CurveShaperSpec { get; set; }
        public HardwareInfo Hardware { get; set; }
        public PboEnvelopeInfo PboEnvelope { get; set; }
        public RunProgressInfo Progress { get; set; }
        public SiliconLotteryInfo SiliconLottery { get; set; }
        public List<CoreRecord> Cores { get; set; }
        public bool HasBaselineAndPbo { get; set; }
        public bool IncludeCinebench { get; set; }

        public UndervoltyState()
        {
            Status = "IDLE";
            ProfileName = string.Empty;
            UpgradedFromProfile = string.Empty;
            CurrentPhase = "Idle";
            StartedUtc = string.Empty;
            UpdatedUtc = string.Empty;
            CompletedUtc = string.Empty;
            AttemptStartedUtc = string.Empty;
            AbortReason = string.Empty;
            AbortCategory = string.Empty;
            PauseReason = string.Empty;
            SafetyBufferCo = 2;
            UserSafetyAddCo = 0;
            SiliconVector = string.Empty;
            CoSummary = string.Empty;
            ActiveProfileId = string.Empty;
            ActiveProfileName = string.Empty;
            CurveShaperTuned = false;
            CurveShaperSpec = string.Empty;
            Hardware = new HardwareInfo();
            PboEnvelope = new PboEnvelopeInfo();
            Progress = new RunProgressInfo();
            SiliconLottery = new SiliconLotteryInfo();
            Cores = new List<CoreRecord>();
        }
    }

    public sealed class PostCrashAlert
    {
        public bool Exists { get; set; }
        public bool Active { get; set; }
        public bool Acknowledged { get; set; }
        public string DetectedUtc { get; set; }
        public string BootTimeUtc { get; set; }
        public string CpuName { get; set; }
        public string PreviousCoMap { get; set; }
        public int PreviousSafetyAddCo { get; set; }
        public int RecommendedSafetyAddCo { get; set; }
        public int AttributedCore { get; set; }
        public bool HasWhea { get; set; }
        public int BugCheckCount { get; set; }
        public int UnexpectedShutdownCount { get; set; }
        public string Reason { get; set; }
        public string ResolvedUtc { get; set; }

        public PostCrashAlert()
        {
            DetectedUtc = string.Empty;
            BootTimeUtc = string.Empty;
            CpuName = string.Empty;
            PreviousCoMap = string.Empty;
            RecommendedSafetyAddCo = 2;
            AttributedCore = -1;
            Reason = string.Empty;
            ResolvedUtc = string.Empty;
        }
    }

    public sealed class BootAutoApplyMeta
    {
        public bool Exists { get; set; }
        public bool Installed { get; set; }
        public string Status { get; set; }
        public string ProfileName { get; set; }
        public string CpuName { get; set; }
        public string Cpuid { get; set; }
        public int PhysicalCores { get; set; }
        public string CoMap { get; set; }
        public string OwnerUserSid { get; set; }
        public bool TrayStartupRegistered { get; set; }
        public int UserSafetyAddCo { get; set; }
        public string LastAppliedUtc { get; set; }
        public string LastVerifiedStableUtc { get; set; }
        public string LastGuardStatus { get; set; }
        public string LastHandledCrashBootUtc { get; set; }

        public BootAutoApplyMeta()
        {
            Status = "NOT_INSTALLED";
            ProfileName = string.Empty;
            CpuName = string.Empty;
            Cpuid = string.Empty;
            CoMap = string.Empty;
            OwnerUserSid = string.Empty;
            LastAppliedUtc = string.Empty;
            LastVerifiedStableUtc = string.Empty;
            LastGuardStatus = string.Empty;
            LastHandledCrashBootUtc = string.Empty;
        }
    }

    public sealed class BootApplyGuard
    {
        public bool Exists { get; set; }
        public string Status { get; set; }
        public string AppliedUtc { get; set; }
        public string TrippedUtc { get; set; }
        public string DetectedUtc { get; set; }
        public string Reason { get; set; }

        public BootApplyGuard()
        {
            Status = "CLEAR";
            AppliedUtc = string.Empty;
            TrippedUtc = string.Empty;
            DetectedUtc = string.Empty;
            Reason = string.Empty;
        }
    }

    public sealed class RunHistoryEntry
    {
        public string Id { get; set; }
        public string CompletedUtc { get; set; }
        public string ProfileName { get; set; }
        public string UpgradedFromProfile { get; set; }
        public string CpuName { get; set; }
        public string Cpuid { get; set; }
        public int PhysicalCores { get; set; }
        public double AvgFinalCo { get; set; }
        public string CoMap { get; set; }
        public double SoakHours { get; set; }
        public string SiliconTier { get; set; }
        public double? SiliconTopPercent { get; set; }
        public double? BclkMhz { get; set; }
        public int? TruePeakFmaxMhz { get; set; }
        public double? PeakTempC { get; set; }
        public int? PboPpt { get; set; }

        public RunHistoryEntry()
        {
            Id = string.Empty;
            CompletedUtc = string.Empty;
            ProfileName = string.Empty;
            UpgradedFromProfile = string.Empty;
            CpuName = string.Empty;
            Cpuid = string.Empty;
            CoMap = string.Empty;
            SiliconTier = string.Empty;
        }
    }

    public sealed class LogEventEntry
    {
        public string TimestampUtc { get; set; }
        public string Level { get; set; }
        public string Phase { get; set; }
        public string EventType { get; set; }
        public string Message { get; set; }

        public LogEventEntry()
        {
            TimestampUtc = string.Empty;
            Level = "INFO";
            Phase = string.Empty;
            EventType = string.Empty;
            Message = string.Empty;
        }
    }

    public sealed class BiosGuideInfo
    {
        public string Vendor { get; set; }
        public string EntryKey { get; set; }
        public string PboPath { get; set; }
        public string CurveOptimizerPath { get; set; }
        public string MenuNote { get; set; }
        public string SaveKey { get; set; }

        public BiosGuideInfo()
        {
            Vendor = "Generic AM5";
            EntryKey = "Del or F2 -> Advanced Mode";
            PboPath = "Advanced -> AMD Overclocking -> Precision Boost Overdrive";
            CurveOptimizerPath = "Advanced -> AMD Overclocking -> Precision Boost Overdrive -> Curve Optimizer";
            MenuNote = "Configure PBO and Curve Optimizer in one BIOS menu only.";
            SaveKey = "F10";
        }
    }

    public sealed class CpuIdentity
    {
        public string CpuName { get; set; }
        public string Cpuid { get; set; }
        public int PhysicalCores { get; set; }
        public int LogicalThreads { get; set; }
        public double BclkMhz { get; set; }
        public string MbVendor { get; set; }
        public string MbName { get; set; }
        public string BiosVersion { get; set; }
        public string ArchGeneration { get; set; }
        public bool IsX3d { get; set; }
        public int Ccds { get; set; }
        public int InitialFmaxMhz { get; set; }
        public int FusedPowerLimitW { get; set; }
        public int ConfiguredPowerLimitW { get; set; }
        public int ConfiguredTempLimitC { get; set; }
        public bool? HasNonZeroInitialCo { get; set; }
        public double MclkMhz { get; set; }
        public double UclkMhz { get; set; }
        public double FclkMhz { get; set; }
        public double VddcrSocV { get; set; }
        public string UclkMode { get; set; }
        public bool? ExpoActive { get; set; }
        public bool CurveShaperSupported { get; set; }
        public bool CurveShaperHasNonZero { get; set; }
        public int DimmCount { get; set; }
        public int TotalRamGb { get; set; }
        public int RamSpeedMts { get; set; }
        public bool IsDualRankRam { get; set; }

        public CpuIdentity()
        {
            CpuName = string.Empty;
            Cpuid = string.Empty;
            BclkMhz = 100.0;
            MbVendor = string.Empty;
            MbName = string.Empty;
            BiosVersion = string.Empty;
            ArchGeneration = string.Empty;
            Ccds = 1;
            InitialFmaxMhz = 0;
            UclkMode = string.Empty;
        }
    }

    public sealed class CpuMatchResult
    {
        public bool Matches { get; set; }
        public bool IsGameModeSubset { get; set; }
        public string Reason { get; set; }

        public CpuMatchResult()
        {
            Matches = true;
            Reason = string.Empty;
        }
    }

    public enum TrayHealthState
    {
        Idle,
        ActiveStable,
        Running,
        PausedAtStock,
        WarningCrashHold,
        CpuChanged,
        Aborted
    }

    public enum SavedProfileRowAction
    {
        View,
        Load,
        LoadSafePlus2,
        Delete
    }

    public sealed class SavedProfileEntry
    {
        public int SchemaVersion { get; set; }
        public string Id { get; set; }
        public string Name { get; set; }
        public string Notes { get; set; }
        public double BclkMhz { get; set; }
        public string SavedUtc { get; set; }
        public string CloudSyncedUtc { get; set; }
        public string CpuName { get; set; }
        public string Cpuid { get; set; }
        public int PhysicalCores { get; set; }
        public int Ccds { get; set; }
        public bool IsX3d { get; set; }
        public string SiliconVector { get; set; }
        public string TuningProfile { get; set; }
        public double AvgCo { get; set; }
        public int MinCo { get; set; }
        public int MaxCo { get; set; }
        public string CoSummary { get; set; }
        public string PboMode { get; set; }
        public int? PboPpt { get; set; }
        public int? PboTdc { get; set; }
        public int? PboEdc { get; set; }
        public int? FmaxMhz { get; set; }
        public double? AllCoreOpsPerSec { get; set; }
        public double? YcMultiSec { get; set; }
        public double? PeakTempC { get; set; }
        public string LotteryTier { get; set; }
        public int? LotteryPercentile { get; set; }

        // Runtime-only metadata (not persisted)
        public string FilePath { get; set; }
        public bool MatchesLiveCpu { get; set; }
        public string CpuMatchReason { get; set; }
        public bool IsActiveMatch { get; set; }
        public IDictionary<string, object> RawState { get; set; }

        public SavedProfileEntry()
        {
            SchemaVersion = 1;
            Id = string.Empty;
            Name = string.Empty;
            Notes = string.Empty;
            BclkMhz = 100.0;
            SavedUtc = string.Empty;
            CloudSyncedUtc = string.Empty;
            CpuName = string.Empty;
            Cpuid = string.Empty;
            Ccds = 1;
            SiliconVector = string.Empty;
            TuningProfile = "Custom";
            CoSummary = string.Empty;
            PboMode = "BIOS_Current";
            LotteryTier = string.Empty;
            FilePath = string.Empty;
            MatchesLiveCpu = true;
            CpuMatchReason = string.Empty;
        }
    }

    public sealed class CloudVaultProfile
    {
        public string ProfileSlug { get; set; }
        public string ProfileLabel { get; set; }
        public string Notes { get; set; }
        public double? BclkMhz { get; set; }
        public string TuningProfile { get; set; }
        public string CpuName { get; set; }
        public string Cpuid { get; set; }
        public int PhysicalCores { get; set; }
        public int Ccds { get; set; }
        public bool IsX3d { get; set; }
        public string SiliconVector { get; set; }
        public double AvgFinalCo { get; set; }
        public string CoSummary { get; set; }
        public string PboMode { get; set; }
        public int? PboPpt { get; set; }
        public int? PboTdc { get; set; }
        public int? PboEdc { get; set; }
        public int? PboFmaxMhz { get; set; }
        public double? AllCoreOpsPerSec { get; set; }
        public double? PeakTempC { get; set; }
        public string LotteryTier { get; set; }
        public int? LotteryPercentile { get; set; }
        public string UpdatedUtc { get; set; }
        public IDictionary<string, object> Payload { get; set; }

        public CloudVaultProfile()
        {
            ProfileSlug = string.Empty;
            ProfileLabel = string.Empty;
            Notes = string.Empty;
            TuningProfile = "Custom";
            CpuName = string.Empty;
            Cpuid = string.Empty;
            Ccds = 1;
            SiliconVector = string.Empty;
            CoSummary = string.Empty;
            PboMode = "BIOS_Current";
            LotteryTier = string.Empty;
            UpdatedUtc = string.Empty;
        }
    }

    public sealed class CloudVaultLookupResult
    {
        public bool Ok { get; set; }
        public string Error { get; set; }
        public List<CloudVaultProfile> Profiles { get; set; }

        public CloudVaultLookupResult()
        {
            Error = string.Empty;
            Profiles = new List<CloudVaultProfile>();
        }
    }

    public sealed class CloudVaultOperationResult
    {
        public bool Ok { get; set; }
        public string Error { get; set; }
        public string UpdatedUtc { get; set; }
        public int AffectedCount { get; set; }

        public CloudVaultOperationResult()
        {
            Error = string.Empty;
            UpdatedUtc = string.Empty;
        }
    }

    public sealed class TelemetryConsentInfo
    {
        public bool HasDecision { get; set; }
        public bool OptedIn { get; set; }
        public string DecidedUtc { get; set; }
        public string Source { get; set; }

        public TelemetryConsentInfo()
        {
            DecidedUtc = string.Empty;
            Source = string.Empty;
        }
    }

    public sealed class PortableFolderCandidate
    {
        public string FolderPath { get; set; }
        public string StateFilePath { get; set; }
        public string CpuName { get; set; }
        public string ProfileName { get; set; }
        public double AvgCo { get; set; }
        public string UpdatedUtc { get; set; }

        public PortableFolderCandidate()
        {
            FolderPath = string.Empty;
            StateFilePath = string.Empty;
            CpuName = string.Empty;
            ProfileName = string.Empty;
            UpdatedUtc = string.Empty;
        }
    }

    public sealed class SiliconCoreObservation
    {
        public int LogicalCore { get; set; }
        public int RoughCo { get; set; }
        public int DeepCo { get; set; }
        public int CombCo { get; set; }
        public int FinalCo { get; set; }
        public int LastFailedStageIdx { get; set; }

        public SiliconCoreObservation()
        {
            LastFailedStageIdx = -1;
        }
    }

    public sealed class SiliconVfObservation
    {
        public string Source { get; set; }
        public string CpuName { get; set; }
        public string Cpuid { get; set; }
        public int PhysicalCores { get; set; }
        public double BclkMhz { get; set; }
        public string ProfileName { get; set; }
        public int ProfileDepth { get; set; }
        public int SafetyBufferCo { get; set; }
        public bool HasFullStageData { get; set; }
        public bool Simulated { get; set; }
        public string TimestampUtc { get; set; }
        public int InitialFmaxMhz { get; set; }
        public int TruePeakFmaxMhz { get; set; }
        public double AvgFinalCo { get; set; }
        public List<SiliconCoreObservation> Cores { get; set; }

        public SiliconVfObservation()
        {
            Source = string.Empty;
            CpuName = string.Empty;
            Cpuid = string.Empty;
            BclkMhz = 100.0;
            ProfileName = string.Empty;
            SafetyBufferCo = 2;
            TimestampUtc = string.Empty;
            Cores = new List<SiliconCoreObservation>();
        }
    }

    public sealed class SiliconCorePrediction
    {
        public int LogicalCore { get; set; }
        public int PredRough { get; set; }
        public int PredDeep { get; set; }
        public int PredComb { get; set; }
        public int PredFinal { get; set; }
        public int UnclampedRough { get; set; }
        public int UnclampedDeep { get; set; }
        public int UnclampedComb { get; set; }
        public int UnclampedFinal { get; set; }
        public double RelDelta { get; set; }
        public int KillerStageIdx { get; set; }

        public SiliconCorePrediction()
        {
            KillerStageIdx = -1;
        }
    }

    public sealed class SiliconVfPrediction
    {
        public bool HasHistory { get; set; }
        public double TargetBclkMhz { get; set; }
        public string Confidence { get; set; }
        public int UncertaintyCo { get; set; }
        public int EffectiveCoMax { get; set; }
        public int ExceedsCeilingCores { get; set; }
        public double PredictedAvgFinalCo { get; set; }
        public int PredictedPeakFmaxMhz { get; set; }
        public List<SiliconCorePrediction> PredictedCores { get; set; }

        public SiliconVfPrediction()
        {
            TargetBclkMhz = 100.0;
            Confidence = "None";
            EffectiveCoMax = 5;
            PredictedCores = new List<SiliconCorePrediction>();
        }
    }

    public sealed class SiliconVfModel
    {
        public bool HasHistory { get; set; }
        public string CpuName { get; set; }
        public string Cpuid { get; set; }
        public int PhysicalCores { get; set; }
        public int InitialFmaxMhz { get; set; }
        public int CoMin { get; set; }
        public int CoMax { get; set; }
        public double LiveBclkMhz { get; set; }
        public int RunCount { get; set; }
        public int KnotCount { get; set; }
        public List<double> SourceBclks { get; set; }
        public List<SiliconVfObservation> Knots { get; set; }
        public double SweetSpotZeroWeakestBclk { get; set; }
        public double SweetSpotZeroMeanBclk { get; set; }
        public double CeilingLimitBclk { get; set; }
        public List<int> StrongestCores { get; set; }
        public List<int> BottleneckCores { get; set; }
        public Dictionary<int, double> CoreRelDelta { get; set; }
        public Dictionary<int, int> CoreKillerStageIdx { get; set; }
        public SiliconVfPrediction LivePrediction { get; set; }

        public SiliconVfModel()
        {
            CpuName = string.Empty;
            Cpuid = string.Empty;
            CoMin = -50;
            CoMax = 5;
            LiveBclkMhz = 100.0;
            SourceBclks = new List<double>();
            Knots = new List<SiliconVfObservation>();
            StrongestCores = new List<int>();
            BottleneckCores = new List<int>();
            CoreRelDelta = new Dictionary<int, double>();
            CoreKillerStageIdx = new Dictionary<int, int>();
            LivePrediction = new SiliconVfPrediction();
        }
    }

    public sealed class AdvisorUnlockItem
    {
        public const string StatusActive = "Active";
        public const string StatusOpportunity = "Opportunity";
        public const string StatusWarning = "Warning";
        public const string StatusSafeInfo = "SafeInfo";

        public string Id { get; set; }
        public string Title { get; set; }
        public string BadgeText { get; set; }
        public string Status { get; set; }
        public string ShortSummary { get; set; }
        public string BiosPath { get; set; }
        public string ActionHint { get; set; }
        public bool IsActionable { get; set; }

        public AdvisorUnlockItem()
        {
            Id = string.Empty;
            Title = string.Empty;
            BadgeText = string.Empty;
            Status = StatusSafeInfo;
            ShortSummary = string.Empty;
            BiosPath = string.Empty;
            ActionHint = string.Empty;
            IsActionable = false;
        }
    }

    public sealed class OnboardingChecklistStep
    {
        public const string VerifyVerified = "Verified";
        public const string VerifyActionNeeded = "ActionNeeded";
        public const string VerifyInfo = "Info";

        public int StepNumber { get; set; }
        public string Id { get; set; }
        public string Title { get; set; }
        public string PlainTitle { get; set; }
        public string PlainStatusText { get; set; }
        public bool NeedsBiosChange { get; set; }
        public string[] BreadcrumbPills { get; set; }
        public string TargetValuePill { get; set; }
        public string WhyShort { get; set; }
        public string LiveVerifyStatus { get; set; }
        public string LiveVerifyText { get; set; }

        public OnboardingChecklistStep()
        {
            Id = string.Empty;
            Title = string.Empty;
            PlainTitle = string.Empty;
            PlainStatusText = string.Empty;
            NeedsBiosChange = false;
            BreadcrumbPills = new string[0];
            TargetValuePill = string.Empty;
            WhyShort = string.Empty;
            LiveVerifyStatus = VerifyInfo;
            LiveVerifyText = string.Empty;
        }
    }

    public sealed class HardwareAdvisorReport
    {
        public string CpuName { get; set; }
        public string MbVendor { get; set; }
        public string MbName { get; set; }
        public string ArchGeneration { get; set; }
        public bool IsZen5 { get; set; }
        public bool IsX3d { get; set; }
        public bool IsDualCcdX3d { get; set; }
        public bool SupportsFmaxBoostOverride { get; set; }
        public bool HasAsyncEclk { get; set; }
        public bool IsEclkActive { get; set; }
        public double LiveBclkMhz { get; set; }
        public int DimmCount { get; set; }
        public int TotalRamGb { get; set; }
        public int RamSpeedMts { get; set; }
        public bool IsDualRankRam { get; set; }
        public string UclkMode { get; set; }
        public double MclkMhz { get; set; }
        public double UclkMhz { get; set; }
        public double FclkMhz { get; set; }
        public double VddcrSocV { get; set; }
        public bool HasUclkPenalty { get; set; }
        public bool HasHighVsoc { get; set; }
        public bool VCacheServiceProbed { get; set; }
        public bool VCacheServiceInstalled { get; set; }
        public bool VCacheServiceRunning { get; set; }
        public bool? WindowsGameModeEnabled { get; set; }
        public bool CurveShaperSupported { get; set; }
        public bool CurveShaperHasNonZero { get; set; }
        public bool HasThermalPptCap { get; set; }
        public int ThermalPptCapW { get; set; }
        public bool ThermalPptCapBypassed { get; set; }
        public string BiosEntryKey { get; set; }
        public string BiosAdvancedHint { get; set; }
        public string BiosSaveKey { get; set; }
        public bool NeedsAnyBiosChange { get; set; }
        public int NeedsBiosChangeCount { get; set; }
        public List<OnboardingChecklistStep> OnboardingSteps { get; set; }
        public List<AdvisorUnlockItem> Unlocks { get; set; }
        public int ReadyStepCount { get; set; }
        public int ActionNeededStepCount { get; set; }
        public int TotalStepCount { get; set; }
        public string ReadinessBadgeText { get; set; }
        public string BiosPocketQrPayload { get; set; }
        public string WatchdogBiosPath { get; set; }
        public string WatchdogTimerTip { get; set; }

        public HardwareAdvisorReport()
        {
            CpuName = "AMD Ryzen AM5";
            MbVendor = "Generic AM5";
            MbName = "AM5 Motherboard";
            ArchGeneration = string.Empty;
            SupportsFmaxBoostOverride = true;
            LiveBclkMhz = 100.0;
            UclkMode = "Unknown";
            BiosEntryKey = "Del or F2";
            BiosAdvancedHint = string.Empty;
            BiosSaveKey = "F10";
            NeedsAnyBiosChange = false;
            NeedsBiosChangeCount = 0;
            OnboardingSteps = new List<OnboardingChecklistStep>();
            Unlocks = new List<AdvisorUnlockItem>();
            ReadinessBadgeText = "Pre-Flight Guide";
            BiosPocketQrPayload = string.Empty;
            WatchdogBiosPath = string.Empty;
            WatchdogTimerTip = string.Empty;
        }

        public AdvisorUnlockItem FindUnlock(string id)
        {
            if (string.IsNullOrEmpty(id) || Unlocks == null)
            {
                return null;
            }
            for (int i = 0; i < Unlocks.Count; i++)
            {
                AdvisorUnlockItem item = Unlocks[i];
                if (item != null && string.Equals(item.Id, id, StringComparison.OrdinalIgnoreCase))
                {
                    return item;
                }
            }
            return null;
        }
    }

    public sealed class UsbTuneCandidate
    {
        public string DriveRoot { get; set; }
        public string UsbDataRoot { get; set; }
        public string SourceFilePath { get; set; }
        public string ProfileId { get; set; }
        public string ProfileName { get; set; }
        public string DisplayName { get; set; }
        public string CpuName { get; set; }
        public string ShortCpuName { get; set; }
        public string Cpuid { get; set; }
        public int PhysicalCores { get; set; }
        public double AvgCo { get; set; }
        public string CompletedUtc { get; set; }
        public string CurveShaperSpec { get; set; }
        public bool MatchesLiveCpu { get; set; }
        public string FingerprintKey { get; set; }

        public UsbTuneCandidate()
        {
            DriveRoot = string.Empty;
            UsbDataRoot = string.Empty;
            SourceFilePath = string.Empty;
            ProfileId = string.Empty;
            ProfileName = "Standard";
            DisplayName = string.Empty;
            CpuName = string.Empty;
            ShortCpuName = string.Empty;
            Cpuid = string.Empty;
            CompletedUtc = string.Empty;
            CurveShaperSpec = string.Empty;
            FingerprintKey = string.Empty;
        }
    }

    public sealed class AppSnapshot
    {
        public string RepoRoot { get; set; }
        public string DataRoot { get; set; }
        public string StateDir { get; set; }
        public string ProfilesDir { get; set; }
        public string ReportsDir { get; set; }
        public string LogsDir { get; set; }
        public bool IsInstalled { get; set; }
        public bool IsRunningFromTransientFolder { get; set; }
        public UndervoltyState State { get; set; }
        public PostCrashAlert CrashAlert { get; set; }
        public BootAutoApplyMeta BootMeta { get; set; }
        public BootApplyGuard BootGuard { get; set; }
        public List<RunHistoryEntry> RunHistory { get; set; }
        public List<LogEventEntry> RecentEvents { get; set; }
        public BiosGuideInfo BiosGuide { get; set; }
        public CpuIdentity LiveCpu { get; set; }
        public CpuMatchResult CpuMatch { get; set; }
        public bool IsCpuUpgradePending { get; set; }
        public string PreviousCpuName { get; set; }
        public bool IsRunActive { get; set; }
        public string ActiveRunProfile { get; set; }
        public string ActiveRunStage { get; set; }
        public bool TrayRunRegistered { get; set; }
        public bool TaskManagerStartupApproved { get; set; }
        public bool StartupAutoApplyEffective { get; set; }
        public TrayHealthState HealthState { get; set; }
        public string HealthBadgeText { get; set; }
        public string NextRecommendedProfile { get; set; }
        public bool CanDeepenRecommended { get; set; }
        public bool HasApplyScript { get; set; }
        public List<SavedProfileEntry> SavedProfiles { get; set; }
        public string ActiveSavedProfileId { get; set; }
        public string ActiveSavedProfileName { get; set; }
        public double? ActiveSavedProfileBclk { get; set; }
        public TelemetryConsentInfo TelemetryConsent { get; set; }
        public string CloudVaultHashPrefix { get; set; }
        public List<CloudVaultProfile> CloudProfiles { get; set; }
        public bool IsCloudShowcaseSynced { get; set; }
        public SiliconVfModel SiliconModel { get; set; }
        public HardwareAdvisorReport AdvisorReport { get; set; }

        public AppSnapshot()
        {
            RepoRoot = string.Empty;
            DataRoot = string.Empty;
            StateDir = string.Empty;
            ProfilesDir = string.Empty;
            ReportsDir = string.Empty;
            LogsDir = string.Empty;
            State = new UndervoltyState();
            CrashAlert = new PostCrashAlert();
            BootMeta = new BootAutoApplyMeta();
            BootGuard = new BootApplyGuard();
            RunHistory = new List<RunHistoryEntry>();
            RecentEvents = new List<LogEventEntry>();
            BiosGuide = new BiosGuideInfo();
            LiveCpu = new CpuIdentity();
            CpuMatch = new CpuMatchResult();
            PreviousCpuName = string.Empty;
            ActiveRunProfile = string.Empty;
            ActiveRunStage = string.Empty;
            TaskManagerStartupApproved = true;
            HealthState = TrayHealthState.Idle;
            HealthBadgeText = "IDLE";
            NextRecommendedProfile = "Standard";
            SavedProfiles = new List<SavedProfileEntry>();
            ActiveSavedProfileId = string.Empty;
            ActiveSavedProfileName = string.Empty;
            TelemetryConsent = new TelemetryConsentInfo();
            CloudVaultHashPrefix = string.Empty;
            CloudProfiles = new List<CloudVaultProfile>();
            SiliconModel = new SiliconVfModel();
            AdvisorReport = new HardwareAdvisorReport();
        }
    }
}
