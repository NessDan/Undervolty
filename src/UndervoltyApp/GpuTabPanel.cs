using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.Threading;
using System.Windows.Forms;

namespace Undervolty.App
{
    /// <summary>
    /// Dedicated 5th top-bar navigation tab ("GPU") inside Undervolty.exe:
    ///   - 4 Hero KPI cards (CORE V/F CURVE, VOLTAGE & POWER, GDDR7 MEMORY, STOCK vs TUNED)
    ///   - Tuning Goal (Sweet-Spot Undervolt, Quiet / Max Efficiency, Max FPS Overclock) & Safety Margin card
    ///   - Automated 5-Phase GPU Discovery (Quick/Standard/Overnight, Start/Stop, live phase/TDR/step strip)
    ///     + Manual Fine-Tune (+/- steppers for Core V/F Offset, Max Boost Cap, GDDR7 Mem Offset, Power Ceiling)
    ///     + Stock-vs-Tuned A/B summary
    ///   - Footer Action Bar (Apply to GPU, Apply GPU on Startup toggle, Save .uvgpu.json, Reset to Stock)
    /// Zero MSI Afterburner dependency.
    /// </summary>
    public sealed class GpuTabControl : DoubleBufferedPanel
    {
        private readonly string _repoRoot;
        private readonly string _stateDirOverride;
        private readonly bool _allowSampleFallback;

        private string _stateDir;
        private string _profilesDir;
        private string _logsDir;

        private GpuCapabilities _liveCaps;
        private GpuDiscoveryState _discoveryState;
        private GpuBootAutoApplyMeta _bootMeta;
        private GpuSmartSwitcherConfig _smartCfg;
        private GpuSmartSwitcherStatus _smartStatus;
        private List<GpuProfileEntry> _savedProfiles;
        private int _probeInFlight;
        private int _actionInFlight;
        private string _lastSyncedDiscoveryStamp;
        private bool _hasExplicitActionStatus;

        // Interactive user selections
        private string _selectedGoalPreset;
        private string _selectedTuneProfile;
        private int _safetyMarginCoreMhz;
        private bool _previewStockZero;
        private bool _manualEdited;
        private int _manualCoreOffsetMhz;
        private int? _manualMaxLockedClockMhz;
        private int _manualMemOffsetMhz;
        private double _manualPowerLimitWatts;
        private string _footerStatus;
        private Color _footerStatusColor;

        // Cached fonts
        private readonly Font _sectionFont;
        private readonly Font _bodyFont;
        private readonly Font _smallFont;
        private readonly Font _microFont;
        private readonly Font _monoFont;
        private readonly Font _monoBoldFont;
        private readonly Font _btnFont;

        // 4 Hero KPI Cards
        private HeroMetricCard _heroCore;
        private HeroMetricCard _heroVoltPower;
        private HeroMetricCard _heroMemory;
        private HeroMetricCard _heroStockVsTuned;

        // Goal & Safety Margin Card
        private DoubleBufferedPanel _goalCard;
        private PillButton _btnGoalSweetSpot;
        private PillButton _btnGoalQuiet;
        private PillButton _btnGoalMaxFps;
        private PillButton _btnMarginExact;
        private PillButton _btnMargin15;
        private PillButton _btnMargin30;
        private PillButton _btnMarginStock;
        private PillButton _btnSmartAutoToggle;
        private PillButton _btnSmartRules;

        // Discovery + Manual Fine-Tune Main Card
        private DoubleBufferedPanel _mainCard;
        private PillButton _btnProfQuick;
        private PillButton _btnProfStandard;
        private PillButton _btnProfOvernight;
        private PillButton _btnStartStopFinder;
        private PillButton _btnLoadSavedProfile;

        // Manual Fine-Tune steppers
        private PillButton _btnCoreMinus;
        private PillButton _btnCorePlus;
        private PillButton _btnCapMinus;
        private PillButton _btnCapPlus;
        private PillButton _btnCapUnlock;
        private PillButton _btnMemMinus;
        private PillButton _btnMemPlus;
        private PillButton _btnPwrMinus;
        private PillButton _btnPwrPlus;

        // Footer Action Bar
        private PillButton _btnApplyGpu;
        private PillButton _btnStartupToggle;
        private PillButton _btnSaveProfile;
        private PillButton _btnResetStock;
        private Label _lblFooterStatus;

        public string HeroCoreValue { get { return _heroCore != null ? _heroCore.ValueText : string.Empty; } }
        public string HeroVoltPowerValue { get { return _heroVoltPower != null ? _heroVoltPower.ValueText : string.Empty; } }
        public string HeroMemoryValue { get { return _heroMemory != null ? _heroMemory.ValueText : string.Empty; } }
        public string HeroStockVsTunedValue { get { return _heroStockVsTuned != null ? _heroStockVsTuned.ValueText : string.Empty; } }
        public string SelectedGoalPreset { get { return _selectedGoalPreset; } }
        public string SelectedTuneProfile { get { return _selectedTuneProfile; } }
        public int SelectedSafetyMarginCoreMhz { get { return _safetyMarginCoreMhz; } }
        public bool PreviewStockZero { get { return _previewStockZero; } }
        public int ManualCoreOffsetMhz { get { return _manualCoreOffsetMhz; } }
        public int? ManualMaxLockedClockMhz { get { return _manualMaxLockedClockMhz; } }
        public int ManualMemOffsetMhz { get { return _manualMemOffsetMhz; } }
        public double ManualPowerLimitWatts { get { return _manualPowerLimitWatts; } }
        public bool IsStartupSwitchOn { get { return _btnStartupToggle != null && _btnStartupToggle.Selected; } }
        public bool IsSmartAutoPilotOn { get { return _btnSmartAutoToggle != null && _btnSmartAutoToggle.Selected; } }
        public string SmartAutoPilotButtonText { get { return _btnSmartAutoToggle != null ? _btnSmartAutoToggle.Text : string.Empty; } }
        public bool IsSmartRulesButtonEnabled { get { return _btnSmartRules != null && _btnSmartRules.Enabled; } }
        public bool IsApplyButtonEnabled { get { return _btnApplyGpu != null && _btnApplyGpu.Enabled; } }
        public bool IsStartupButtonEnabled { get { return _btnStartupToggle != null && _btnStartupToggle.Enabled; } }
        public bool IsSaveProfileButtonEnabled { get { return _btnSaveProfile != null && _btnSaveProfile.Enabled; } }
        public bool IsResetButtonEnabled { get { return _btnResetStock != null && _btnResetStock.Enabled; } }
        public string FooterStatusText { get { return _lblFooterStatus != null ? _lblFooterStatus.Text : string.Empty; } }
        public string StartStopButtonText { get { return _btnStartStopFinder != null ? _btnStartStopFinder.Text : string.Empty; } }

        public GpuTabControl(string repoRoot, string stateDirOverride, bool allowSampleFallback)
        {
            _repoRoot = repoRoot ?? string.Empty;
            _stateDirOverride = stateDirOverride ?? string.Empty;
            _allowSampleFallback = allowSampleFallback;

            _selectedGoalPreset = GpuGoalPreset.SweetSpot;
            _selectedTuneProfile = GpuTuneProfile.Standard;
            _safetyMarginCoreMhz = -15;
            _previewStockZero = false;
            _manualPowerLimitWatts = 360.0;
            _footerStatus = "Zero Afterburner · NVML v1 (0x01000018) + NVAPI mV ready.";
            _footerStatusColor = DarkTheme.TextSecondary;

            _liveCaps = new GpuCapabilities();
            _discoveryState = new GpuDiscoveryState();
            _bootMeta = new GpuBootAutoApplyMeta();
            _smartCfg = new GpuSmartSwitcherConfig();
            _smartStatus = new GpuSmartSwitcherStatus();
            _savedProfiles = new List<GpuProfileEntry>();

            _sectionFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _microFont = DarkTheme.CreateFont(10f, FontStyle.Bold);
            _monoFont = DarkTheme.CreateMonoFont(11f, FontStyle.Regular);
            _monoBoldFont = DarkTheme.CreateMonoFont(12f, FontStyle.Bold);
            _btnFont = DarkTheme.CreateFont(12f, FontStyle.Bold);

            BackColor = DarkTheme.BgCanvas;
            Size = new Size(1040, 582);

            ResolvePaths();
            BuildLayout();
            BindUi();
        }

        private void ResolvePaths()
        {
            if (!string.IsNullOrEmpty(_stateDirOverride))
            {
                _stateDir = _stateDirOverride;
                string parent = Path.GetDirectoryName(_stateDirOverride.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                if (string.IsNullOrEmpty(parent)) parent = _stateDirOverride;
                _profilesDir = Path.Combine(parent, "profiles");
                _logsDir = Path.Combine(parent, "logs");
            }
            else
            {
                string dataRoot = StateService.ResolveDataRoot(_repoRoot);
                _stateDir = Path.Combine(dataRoot, "state");
                _profilesDir = Path.Combine(dataRoot, "profiles");
                _logsDir = Path.Combine(dataRoot, "logs");
            }
        }

        public void SetDataDirs(string stateDir, string profilesDir, string logsDir)
        {
            if (!string.IsNullOrEmpty(stateDir)) _stateDir = stateDir;
            if (!string.IsNullOrEmpty(profilesDir)) _profilesDir = profilesDir;
            if (!string.IsNullOrEmpty(logsDir)) _logsDir = logsDir;
        }

        private HeroMetricCard CreateHeroCard(int x, int y, int w, int h, string label, Color accent)
        {
            HeroMetricCard card = new HeroMetricCard();
            card.Location = new Point(x, y);
            card.Size = new Size(w, h);
            card.LabelText = label;
            card.ValueText = "—";
            card.SubText = string.Empty;
            card.AccentColor = accent;
            return card;
        }

        private void BuildLayout()
        {
            // 1. 4 Hero KPI Cards (y = 0..84)
            _heroCore = CreateHeroCard(0, 0, 249, 84, "CORE V/F CURVE", DarkTheme.AccentCyan);
            _heroVoltPower = CreateHeroCard(263, 0, 249, 84, "VOLTAGE & POWER", DarkTheme.AccentGreen);
            _heroMemory = CreateHeroCard(526, 0, 249, 84, "GDDR7 MEMORY", DarkTheme.AccentPurple);
            _heroStockVsTuned = CreateHeroCard(789, 0, 251, 84, "STOCK vs TUNED", DarkTheme.AccentAmber);

            Controls.Add(_heroCore);
            Controls.Add(_heroVoltPower);
            Controls.Add(_heroMemory);
            Controls.Add(_heroStockVsTuned);

            // 2. Tuning Goal & Safety Margin Card (y = 94..186)
            _goalCard = new DoubleBufferedPanel();
            _goalCard.Location = new Point(0, 94);
            _goalCard.Size = new Size(1040, 92);
            _goalCard.Paint += PaintGoalCard;
            Controls.Add(_goalCard);

            _btnGoalSweetSpot = MakeGoalButton("Sweet-Spot Undervolt", 124, 11, 200, DarkTheme.AccentCyan, GpuGoalPreset.SweetSpot);
            _btnGoalQuiet = MakeGoalButton("Quiet / Max Efficiency", 332, 11, 198, DarkTheme.AccentGreen, GpuGoalPreset.Quiet);
            _btnGoalMaxFps = MakeGoalButton("Max FPS Overclock", 538, 11, 178, DarkTheme.AccentPurple, GpuGoalPreset.MaxFps);
            _goalCard.Controls.Add(_btnGoalSweetSpot);
            _goalCard.Controls.Add(_btnGoalQuiet);
            _goalCard.Controls.Add(_btnGoalMaxFps);

            _btnMarginExact = MakeMarginButton("+0 Exact", 124, 52, 82, DarkTheme.AccentCyan, 0, false);
            _btnMargin15 = MakeMarginButton("-15 MHz Safer", 212, 52, 112, DarkTheme.AccentCyan, -15, false);
            _btnMargin30 = MakeMarginButton("-30 MHz Extra Safe", 330, 52, 138, DarkTheme.AccentCyan, -30, false);
            _btnMarginStock = MakeMarginButton("Stock 0 (Pause)", 474, 52, 124, DarkTheme.AccentAmber, 0, true);
            _goalCard.Controls.Add(_btnMarginExact);
            _goalCard.Controls.Add(_btnMargin15);
            _goalCard.Controls.Add(_btnMargin30);
            _goalCard.Controls.Add(_btnMarginStock);

            _btnSmartAutoToggle = new PillButton();
            _btnSmartAutoToggle.ShowToggleSwitch = true;
            _btnSmartAutoToggle.Text = "Smart Auto-Pilot";
            _btnSmartAutoToggle.Font = _smallFont;
            _btnSmartAutoToggle.AccentColor = DarkTheme.AccentCyan;
            _btnSmartAutoToggle.CornerRadius = 8;
            _btnSmartAutoToggle.Location = new Point(628, 51);
            _btnSmartAutoToggle.Size = new Size(248, 31);
            _btnSmartAutoToggle.Click += OnToggleSmartAutoPilotClicked;
            _goalCard.Controls.Add(_btnSmartAutoToggle);

            _btnSmartRules = new PillButton();
            _btnSmartRules.Text = "Rules & Live...";
            _btnSmartRules.Font = _smallFont;
            _btnSmartRules.AccentColor = DarkTheme.AccentPurple;
            _btnSmartRules.CornerRadius = 8;
            _btnSmartRules.Location = new Point(884, 51);
            _btnSmartRules.Size = new Size(140, 31);
            _btnSmartRules.Click += OnSmartRulesClicked;
            _goalCard.Controls.Add(_btnSmartRules);

            // 3. Automated 5-Phase GPU Discovery / Manual Fine-Tune Card (y = 196..522)
            _mainCard = new DoubleBufferedPanel();
            _mainCard.Location = new Point(0, 196);
            _mainCard.Size = new Size(1040, 326);
            _mainCard.Paint += PaintMainCard;
            Controls.Add(_mainCard);

            // Left Column: Automated 5-Phase Discovery Controls
            _btnProfQuick = MakeProfileButton("Quick (~4m)", 16, 44, 112, GpuTuneProfile.Quick);
            _btnProfStandard = MakeProfileButton("Standard (~12m)", 136, 44, 132, GpuTuneProfile.Standard);
            _btnProfOvernight = MakeProfileButton("Overnight (~45m)", 276, 44, 136, GpuTuneProfile.Overnight);
            _mainCard.Controls.Add(_btnProfQuick);
            _mainCard.Controls.Add(_btnProfStandard);
            _mainCard.Controls.Add(_btnProfOvernight);

            _btnStartStopFinder = new PillButton();
            _btnStartStopFinder.Text = "Start GPU Finder";
            _btnStartStopFinder.Font = _btnFont;
            _btnStartStopFinder.IsPrimary = true;
            _btnStartStopFinder.AccentColor = DarkTheme.AccentCyan;
            _btnStartStopFinder.Location = new Point(422, 43);
            _btnStartStopFinder.Size = new Size(166, 36);
            _btnStartStopFinder.Click += OnStartStopFinderClicked;
            _mainCard.Controls.Add(_btnStartStopFinder);

            // Right Column: Load Saved Profile button + 4 Manual Fine-Tune Stepper Rows
            _btnLoadSavedProfile = new PillButton();
            _btnLoadSavedProfile.Text = "Load .uvgpu...";
            _btnLoadSavedProfile.Font = _smallFont;
            _btnLoadSavedProfile.AccentColor = DarkTheme.TextSecondary;
            _btnLoadSavedProfile.Location = new Point(910, 10);
            _btnLoadSavedProfile.Size = new Size(114, 26);
            _btnLoadSavedProfile.Click += OnLoadSavedProfileClicked;
            _mainCard.Controls.Add(_btnLoadSavedProfile);

            // Row 1: Core V/F Offset (-15 / +15)
            _btnCoreMinus = MakeStepperButton("−15", 802, 46, 52, delegate { NudgeManualCore(-15); });
            _btnCorePlus = MakeStepperButton("+15", 972, 46, 52, delegate { NudgeManualCore(15); });
            _mainCard.Controls.Add(_btnCoreMinus);
            _mainCard.Controls.Add(_btnCorePlus);

            // Row 2: Max Boost Cap (-30 / +30 + Auto)
            _btnCapUnlock = MakeStepperButton("Auto", 748, 88, 48, delegate
            {
                _previewStockZero = false;
                _manualEdited = true;
                _manualMaxLockedClockMhz = _manualMaxLockedClockMhz.HasValue ? (int?)null : (int?)GetDefaultTargetCapMhz();
                BindUi();
            });
            _btnCapMinus = MakeStepperButton("−30", 802, 88, 52, delegate { NudgeManualCap(-30); });
            _btnCapPlus = MakeStepperButton("+30", 972, 88, 52, delegate { NudgeManualCap(30); });
            _mainCard.Controls.Add(_btnCapUnlock);
            _mainCard.Controls.Add(_btnCapMinus);
            _mainCard.Controls.Add(_btnCapPlus);

            // Row 3: GDDR7 Mem Offset (-250 / +250)
            _btnMemMinus = MakeStepperButton("−250", 802, 130, 52, delegate { NudgeManualMem(-250); });
            _btnMemPlus = MakeStepperButton("+250", 972, 130, 52, delegate { NudgeManualMem(250); });
            _mainCard.Controls.Add(_btnMemMinus);
            _mainCard.Controls.Add(_btnMemPlus);

            // Row 4: Power Ceiling (-10 / +10 W)
            _btnPwrMinus = MakeStepperButton("−10W", 802, 172, 52, delegate { NudgeManualPower(-10.0); });
            _btnPwrPlus = MakeStepperButton("+10W", 972, 172, 52, delegate { NudgeManualPower(10.0); });
            _mainCard.Controls.Add(_btnPwrMinus);
            _mainCard.Controls.Add(_btnPwrPlus);

            // 4. Footer Action Bar (y = 532..574)
            _btnApplyGpu = new PillButton();
            _btnApplyGpu.Text = "Apply to GPU";
            _btnApplyGpu.Font = _btnFont;
            _btnApplyGpu.IsPrimary = true;
            _btnApplyGpu.AccentColor = DarkTheme.AccentCyan;
            _btnApplyGpu.Location = new Point(0, 532);
            _btnApplyGpu.Size = new Size(146, 42);
            _btnApplyGpu.Click += OnApplyGpuClicked;
            Controls.Add(_btnApplyGpu);

            _btnStartupToggle = new PillButton();
            _btnStartupToggle.ShowToggleSwitch = true;
            _btnStartupToggle.Text = "Apply GPU on Startup";
            _btnStartupToggle.Font = _btnFont;
            _btnStartupToggle.AccentColor = DarkTheme.AccentCyan;
            _btnStartupToggle.Location = new Point(154, 532);
            _btnStartupToggle.Size = new Size(218, 42);
            _btnStartupToggle.Click += OnToggleGpuStartupClicked;
            Controls.Add(_btnStartupToggle);

            _btnSaveProfile = new PillButton();
            _btnSaveProfile.Text = "Save .uvgpu.json";
            _btnSaveProfile.Font = _btnFont;
            _btnSaveProfile.AccentColor = DarkTheme.AccentPurple;
            _btnSaveProfile.Location = new Point(380, 532);
            _btnSaveProfile.Size = new Size(144, 42);
            _btnSaveProfile.Click += OnSaveGpuProfileClicked;
            Controls.Add(_btnSaveProfile);

            _btnResetStock = new PillButton();
            _btnResetStock.Text = "Reset to Stock";
            _btnResetStock.Font = _btnFont;
            _btnResetStock.AccentColor = DarkTheme.AccentAmber;
            _btnResetStock.Location = new Point(532, 532);
            _btnResetStock.Size = new Size(132, 42);
            _btnResetStock.Click += OnResetStockClicked;
            Controls.Add(_btnResetStock);

            _lblFooterStatus = new Label();
            _lblFooterStatus.UseMnemonic = false;
            _lblFooterStatus.AutoEllipsis = true;
            _lblFooterStatus.Font = _smallFont;
            _lblFooterStatus.ForeColor = DarkTheme.TextSecondary;
            _lblFooterStatus.TextAlign = ContentAlignment.MiddleRight;
            _lblFooterStatus.Location = new Point(674, 532);
            _lblFooterStatus.Size = new Size(366, 42);
            Controls.Add(_lblFooterStatus);
        }

        private PillButton MakeGoalButton(string text, int x, int y, int w, Color accent, string presetKey)
        {
            PillButton btn = new PillButton();
            btn.Text = text;
            btn.Font = _smallFont;
            btn.AccentColor = accent;
            btn.CornerRadius = 8;
            btn.Location = new Point(x, y);
            btn.Size = new Size(w, 32);
            btn.Click += delegate { SelectGoalPreset(presetKey); };
            return btn;
        }

        private PillButton MakeMarginButton(string text, int x, int y, int w, Color accent, int coreMarginMhz, bool stockPause)
        {
            PillButton btn = new PillButton();
            btn.Text = text;
            btn.Font = _smallFont;
            btn.AccentColor = accent;
            btn.CornerRadius = 8;
            btn.Location = new Point(x, y);
            btn.Size = new Size(w, 30);
            btn.Click += delegate { SelectSafetyMargin(coreMarginMhz, stockPause); };
            return btn;
        }

        private PillButton MakeProfileButton(string text, int x, int y, int w, string profileKey)
        {
            PillButton btn = new PillButton();
            btn.Text = text;
            btn.Font = _smallFont;
            btn.AccentColor = DarkTheme.AccentCyan;
            btn.CornerRadius = 8;
            btn.Location = new Point(x, y);
            btn.Size = new Size(w, 34);
            btn.Click += delegate { SelectTuneProfile(profileKey); };
            return btn;
        }

        private PillButton MakeStepperButton(string text, int x, int y, int w, EventHandler onClick)
        {
            PillButton btn = new PillButton();
            btn.Text = text;
            btn.Font = _smallFont;
            btn.AccentColor = DarkTheme.AccentCyan;
            btn.CornerRadius = 6;
            btn.Location = new Point(x, y);
            btn.Size = new Size(w, 30);
            btn.Click += onClick;
            return btn;
        }

        public void SelectGoalPreset(string presetKey)
        {
            _selectedGoalPreset = GpuGoalPreset.Normalize(presetKey);
            _previewStockZero = false;
            _manualEdited = false;
            ApplyPresetDefaultsToManual();
            BindUi();
        }

        public void SelectSafetyMargin(int coreMarginMhz, bool stockZero)
        {
            _previewStockZero = stockZero;
            if (!stockZero)
            {
                _safetyMarginCoreMhz = coreMarginMhz;
                _manualEdited = false;
                ApplyPresetDefaultsToManual();
            }
            BindUi();
        }

        public void SelectTuneProfile(string profileKey)
        {
            _selectedTuneProfile = GpuTuneProfile.Normalize(profileKey);
            BindUi();
        }

        private int GetDefaultTargetCapMhz()
        {
            int stockMhz = (_discoveryState != null && _discoveryState.Baseline != null && _discoveryState.Baseline.CoreClockMhz > 0)
                ? _discoveryState.Baseline.CoreClockMhz
                : 0;
            int? cap;
            double? pwrW, pwrPct;
            GpuGoalPreset.ComputePresetTargets(_selectedGoalPreset, _liveCaps, stockMhz, out cap, out pwrW, out pwrPct);
            return cap.HasValue ? cap.Value : 2820;
        }

        private void ApplyPresetDefaultsToManual()
        {
            int stockMhz = (_discoveryState != null && _discoveryState.Baseline != null && _discoveryState.Baseline.CoreClockMhz > 0)
                ? _discoveryState.Baseline.CoreClockMhz
                : 0;
            int? cap;
            double? pwrW, pwrPct;
            GpuGoalPreset.ComputePresetTargets(_selectedGoalPreset, _liveCaps, stockMhz, out cap, out pwrW, out pwrPct);
            _manualMaxLockedClockMhz = cap;
            if (pwrW.HasValue && pwrW.Value > 0)
            {
                _manualPowerLimitWatts = pwrW.Value;
            }
            SyncManualFromDiscoveredAndMargin();
        }

        private void SyncManualFromDiscoveredAndMargin()
        {
            if (_discoveryState != null && _discoveryState.Discovered != null &&
                (_discoveryState.Discovered.CoreClockOffsetMhz > 0 || _discoveryState.Discovered.MemClockOffsetMhz > 0))
            {
                int memMargin = _safetyMarginCoreMhz == 0 ? 0 : (_safetyMarginCoreMhz <= -30 ? -500 : -250);
                _manualCoreOffsetMhz = Math.Max(0, _discoveryState.Discovered.CoreClockOffsetMhz + _safetyMarginCoreMhz);
                _manualMemOffsetMhz = Math.Max(0, _discoveryState.Discovered.MemClockOffsetMhz + memMargin);
                if (!_manualEdited && string.Equals(_discoveryState.GoalPreset, _selectedGoalPreset, StringComparison.OrdinalIgnoreCase))
                {
                    _manualMaxLockedClockMhz = _discoveryState.Discovered.MaxLockedClockMhz;
                    if (_discoveryState.Discovered.PowerLimitWatts.HasValue)
                    {
                        _manualPowerLimitWatts = _discoveryState.Discovered.PowerLimitWatts.Value;
                    }
                }
            }
            else if (_liveCaps != null && _liveCaps.Detected && !_manualEdited)
            {
                _manualCoreOffsetMhz = _liveCaps.CoreClockOffsetMhz.HasValue ? _liveCaps.CoreClockOffsetMhz.Value : 0;
                _manualMemOffsetMhz = _liveCaps.MemClockOffsetMhz.HasValue ? _liveCaps.MemClockOffsetMhz.Value : 0;
                if (_liveCaps.PowerLimitWatts.HasValue && _liveCaps.PowerLimitWatts.Value > 0 && _selectedGoalPreset == GpuGoalPreset.SweetSpot)
                {
                    _manualPowerLimitWatts = _liveCaps.PowerLimitWatts.Value;
                }
            }
        }

        private void NudgeManualCore(int delta)
        {
            _previewStockZero = false;
            _manualEdited = true;
            int minC = (_liveCaps != null && _liveCaps.CoreOffsetMinMhz.HasValue) ? _liveCaps.CoreOffsetMinMhz.Value : -1000;
            int maxC = (_liveCaps != null && _liveCaps.CoreOffsetMaxMhz.HasValue) ? _liveCaps.CoreOffsetMaxMhz.Value : 1000;
            _manualCoreOffsetMhz = Math.Max(minC, Math.Min(maxC, _manualCoreOffsetMhz + delta));
            BindUi();
        }

        private void NudgeManualCap(int delta)
        {
            _previewStockZero = false;
            _manualEdited = true;
            int cur = _manualMaxLockedClockMhz.HasValue ? _manualMaxLockedClockMhz.Value : GetDefaultTargetCapMhz();
            int maxBoost = (_liveCaps != null && _liveCaps.MaxCoreClockMhz.HasValue && _liveCaps.MaxCoreClockMhz.Value > 0)
                ? (_liveCaps.MaxCoreClockMhz.Value + 300)
                : 3500;
            _manualMaxLockedClockMhz = Math.Max(1200, Math.Min(maxBoost, cur + delta));
            BindUi();
        }

        private void NudgeManualMem(int delta)
        {
            _previewStockZero = false;
            _manualEdited = true;
            int minM = (_liveCaps != null && _liveCaps.MemOffsetMinMhz.HasValue) ? _liveCaps.MemOffsetMinMhz.Value : -2000;
            int maxM = (_liveCaps != null && _liveCaps.MemOffsetMaxMhz.HasValue) ? _liveCaps.MemOffsetMaxMhz.Value : 6000;
            _manualMemOffsetMhz = Math.Max(minM, Math.Min(maxM, _manualMemOffsetMhz + delta));
            BindUi();
        }

        private void NudgeManualPower(double delta)
        {
            _previewStockZero = false;
            _manualEdited = true;
            double minW = (_liveCaps != null && _liveCaps.PowerLimitMinW.HasValue) ? _liveCaps.PowerLimitMinW.Value : 150.0;
            double maxW = (_liveCaps != null && _liveCaps.PowerLimitMaxW.HasValue) ? _liveCaps.PowerLimitMaxW.Value : 450.0;
            _manualPowerLimitWatts = Math.Round(Math.Max(minW, Math.Min(maxW, _manualPowerLimitWatts + delta)), 1);
            BindUi();
        }

        public GpuTuningSettings GetEffectivePendingSettings()
        {
            GpuTuningSettings s = new GpuTuningSettings();
            if (_previewStockZero)
            {
                s.CoreClockOffsetMhz = 0;
                s.MaxLockedClockMhz = null;
                s.MemClockOffsetMhz = 0;
                s.PowerLimitWatts = (_liveCaps != null && _liveCaps.PowerLimitDefaultW.HasValue) ? _liveCaps.PowerLimitDefaultW : (double?)null;
                s.PowerLimitPct = 100.0;
                return s;
            }
            s.CoreClockOffsetMhz = _manualCoreOffsetMhz;
            s.MaxLockedClockMhz = _manualMaxLockedClockMhz;
            s.MemClockOffsetMhz = _manualMemOffsetMhz;
            s.PowerLimitWatts = _manualPowerLimitWatts > 0 ? (double?)_manualPowerLimitWatts : null;
            if (_liveCaps != null && _liveCaps.PowerLimitDefaultW.HasValue && _liveCaps.PowerLimitDefaultW.Value > 0 && s.PowerLimitWatts.HasValue)
            {
                s.PowerLimitPct = Math.Round((s.PowerLimitWatts.Value / _liveCaps.PowerLimitDefaultW.Value) * 100.0, 1);
            }
            return s;
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            BindUi();
        }

        private static string GetDiscoverySyncStamp(GpuDiscoveryState st)
        {
            if (st == null) return string.Empty;
            return (st.UpdatedUtc ?? string.Empty) + "|" + (st.Status ?? string.Empty) + "|" + (st.CompletedUtc ?? string.Empty);
        }

        public void ProbeLiveHardwareSynchronously()
        {
            try
            {
                LiveNvidiaGpuBackend hw = new LiveNvidiaGpuBackend(0);
                GpuCapabilities caps = hw.ProbeCapabilities();
                _liveCaps = caps;
                if (!_manualEdited && _liveCaps.Detected &&
                    (_discoveryState == null || _discoveryState.Discovered == null || _discoveryState.Discovered.CoreClockOffsetMhz == 0))
                {
                    ApplyPresetDefaultsToManual();
                }
                BindUi();
            }
            catch
            {
            }
        }

        public void RefreshFromDiskAndHardwareAsync(bool probeLiveGpu)
        {
            try
            {
                _discoveryState = GpuStateService.LoadDiscoveryState(_stateDir);
                _bootMeta = GpuStateService.LoadGpuBootMeta(_stateDir);
                _smartCfg = GpuSmartSwitcherService.LoadConfig(_stateDir);
                _smartStatus = GpuSmartSwitcherService.LoadStatus(_stateDir);
                _savedProfiles = GpuStateService.ListGpuProfiles(_profilesDir);

                string stamp = GetDiscoverySyncStamp(_discoveryState);
                bool discoveryChanged = !string.Equals(stamp, _lastSyncedDiscoveryStamp, StringComparison.Ordinal);
                if (discoveryChanged)
                {
                    _lastSyncedDiscoveryStamp = stamp;
                    if (!_manualEdited && _discoveryState != null && _discoveryState.Discovered != null &&
                        (_discoveryState.Discovered.CoreClockOffsetMhz > 0 || _discoveryState.Discovered.MemClockOffsetMhz > 0))
                    {
                        _selectedGoalPreset = GpuGoalPreset.Normalize(_discoveryState.GoalPreset);
                        _selectedTuneProfile = GpuTuneProfile.Normalize(_discoveryState.TuneProfile);
                        _safetyMarginCoreMhz = _discoveryState.SafetyMarginCoreMhz;
                        SyncManualFromDiscoveredAndMargin();
                    }
                }
            }
            catch
            {
            }

            if (probeLiveGpu && !_allowSampleFallback && Interlocked.CompareExchange(ref _probeInFlight, 1, 0) == 0)
            {
                ThreadPool.QueueUserWorkItem(delegate
                {
                    try
                    {
                        LiveNvidiaGpuBackend hw = new LiveNvidiaGpuBackend(0);
                        GpuCapabilities caps = hw.ProbeCapabilities();
                        // Always store live probe result even if handle is not yet created so it is never lost
                        _liveCaps = caps;
                        if (IsHandleCreated && !IsDisposed)
                        {
                            BeginInvoke((MethodInvoker)delegate
                            {
                                _liveCaps = caps;
                                if (!_manualEdited && _liveCaps.Detected &&
                                    (_discoveryState == null || _discoveryState.Discovered == null || _discoveryState.Discovered.CoreClockOffsetMhz == 0))
                                {
                                    ApplyPresetDefaultsToManual();
                                }
                                BindUi();
                            });
                        }
                    }
                    catch
                    {
                    }
                    finally
                    {
                        Interlocked.Exchange(ref _probeInFlight, 0);
                    }
                });
            }

            BindUi();
        }

        /// <summary>
        /// Deterministic simulated showcase/test binding (never touches real GPU hardware).
        /// </summary>
        public void ApplySimulatedPreviewForTest(GpuCapabilities caps, GpuDiscoveryState state, GpuBootAutoApplyMeta bootMeta)
        {
            _liveCaps = caps ?? new GpuCapabilities();
            _discoveryState = state ?? new GpuDiscoveryState();
            _bootMeta = bootMeta ?? new GpuBootAutoApplyMeta();
            _lastSyncedDiscoveryStamp = GetDiscoverySyncStamp(_discoveryState);
            _selectedGoalPreset = GpuGoalPreset.Normalize(_discoveryState.GoalPreset);
            _selectedTuneProfile = GpuTuneProfile.Normalize(_discoveryState.TuneProfile);
            _safetyMarginCoreMhz = _discoveryState.SafetyMarginCoreMhz;
            _previewStockZero = false;
            _manualEdited = false;
            ApplyPresetDefaultsToManual();
            BindUi();
        }

        public void BindUi()
        {
            GpuCapabilities caps = (_liveCaps != null && _liveCaps.Detected)
                ? _liveCaps
                : (_discoveryState != null && _discoveryState.Hardware != null ? _discoveryState.Hardware : new GpuCapabilities());
            GpuTuningSettings pending = GetEffectivePendingSettings();
            bool isRunning = _discoveryState != null && string.Equals(_discoveryState.Status, "RUNNING", StringComparison.OrdinalIgnoreCase);
            bool hasCompleted = _discoveryState != null && string.Equals(_discoveryState.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);

            // 1. Hero Card 1: CORE V/F CURVE
            if (_previewStockZero)
            {
                _heroCore.ValueText = "Stock 0 MHz";
                _heroCore.SubText = "Paused at factory V/F curve";
                _heroCore.AccentColor = DarkTheme.AccentAmber;
            }
            else
            {
                string coreVal = pending.CoreClockOffsetMhz == 0
                    ? "0 MHz (Stock)"
                    : string.Format(CultureInfo.InvariantCulture, "{0:+#;-#;0} MHz", pending.CoreClockOffsetMhz);
                string capPart = pending.MaxLockedClockMhz.HasValue
                    ? string.Format(CultureInfo.InvariantCulture, "Cap {0} MHz", pending.MaxLockedClockMhz.Value)
                    : "Unlocked Boost";
                string livePart = caps.CurrentCoreClockMhz.HasValue
                    ? string.Format(CultureInfo.InvariantCulture, " · Live {0} MHz", caps.CurrentCoreClockMhz.Value)
                    : string.Empty;
                _heroCore.ValueText = coreVal;
                _heroCore.SubText = capPart + livePart;
                _heroCore.AccentColor = DarkTheme.AccentCyan;
            }
            _heroCore.Invalidate();

            // 2. Hero Card 2: VOLTAGE & POWER (Live NVAPI mV + NVML W/°C)
            double dispMv = (hasCompleted && _discoveryState.Tuned != null && _discoveryState.Tuned.VoltageMv > 0 && !_previewStockZero)
                ? _discoveryState.Tuned.VoltageMv
                : (caps.CoreVoltageMv.HasValue ? caps.CoreVoltageMv.Value : 0.0);
            double dispW = (hasCompleted && _discoveryState.Tuned != null && _discoveryState.Tuned.PowerWatts > 0 && !_previewStockZero)
                ? _discoveryState.Tuned.PowerWatts
                : (caps.PowerDrawWatts.HasValue ? caps.PowerDrawWatts.Value : 0.0);
            double dispTemp = (hasCompleted && _discoveryState.Tuned != null && _discoveryState.Tuned.TempC > 0 && !_previewStockZero)
                ? _discoveryState.Tuned.TempC
                : (caps.TemperatureC.HasValue ? caps.TemperatureC.Value : 0.0);

            if (dispMv > 0 || dispW > 0)
            {
                _heroVoltPower.ValueText = dispMv > 0
                    ? string.Format(CultureInfo.InvariantCulture, "{0:F0} mV · {1:F0} W", dispMv, dispW)
                    : string.Format(CultureInfo.InvariantCulture, "{0:F0} W · {1:F0}°C", dispW, dispTemp);

                if (hasCompleted && _discoveryState.Delta != null && !_previewStockZero)
                {
                    _heroVoltPower.SubText = string.Format(
                        CultureInfo.InvariantCulture,
                        "{0:+0;-0;0} mV · {1:+0;-0;0} W vs stock · {2:F0}°C",
                        _discoveryState.Delta.VoltageDeltaMv,
                        _discoveryState.Delta.PowerDeltaWatts,
                        dispTemp);
                }
                else
                {
                    string limStr = caps.PowerLimitWatts.HasValue
                        ? string.Format(CultureInfo.InvariantCulture, "Limit {0:F0} W", caps.PowerLimitWatts.Value)
                        : "Live NVML";
                    string mvTag = caps.NvapiVoltageSupported ? " · NVAPI live" : string.Empty;
                    _heroVoltPower.SubText = string.Format(CultureInfo.InvariantCulture, "{0:F0}°C · {1}{2}", dispTemp, limStr, mvTag);
                }
            }
            else
            {
                _heroVoltPower.ValueText = "No NVIDIA GPU";
                _heroVoltPower.SubText = string.IsNullOrEmpty(caps.Error) ? "Waiting for NVML + NVAPI..." : caps.Error;
            }
            _heroVoltPower.Invalidate();

            // 3. Hero Card 3: GDDR7 MEMORY
            _heroMemory.ValueText = pending.MemClockOffsetMhz == 0
                ? "+0 MHz"
                : string.Format(CultureInfo.InvariantCulture, "{0:+#;-#;0} MHz", pending.MemClockOffsetMhz);
            if (hasCompleted && _discoveryState.Tuned != null && _discoveryState.Tuned.VramBandwidthGbs > 0 && !_previewStockZero)
            {
                _heroMemory.SubText = string.Format(
                    CultureInfo.InvariantCulture,
                    "Knee {0:F0} GB/s ({1:+0.0;-0.0;0.0}%)",
                    _discoveryState.Tuned.VramBandwidthGbs,
                    _discoveryState.Delta != null ? _discoveryState.Delta.VramBandwidthDeltaPct : 0.0);
            }
            else if (caps.MaxMemClockMhz.HasValue && caps.MaxMemClockMhz.Value > 0)
            {
                _heroMemory.SubText = string.Format(
                    CultureInfo.InvariantCulture,
                    "Max {0} MHz · Range {1:+#;-#;0}",
                    caps.MaxMemClockMhz.Value,
                    caps.MemOffsetMaxMhz.HasValue ? caps.MemOffsetMaxMhz.Value : 6000);
            }
            else
            {
                _heroMemory.SubText = "GDDR7 ECC bandwidth-knee sweep";
            }
            _heroMemory.Invalidate();

            // 4. Hero Card 4: STOCK vs TUNED
            if (isRunning)
            {
                _heroStockVsTuned.ValueText = string.Format(CultureInfo.InvariantCulture, "Phase {0}/4 · {1:F0}%", _discoveryState.PhaseIndex, _discoveryState.PercentComplete);
                _heroStockVsTuned.SubText = _discoveryState.TdrRecoveryCount > 0
                    ? string.Format(CultureInfo.InvariantCulture, "Running · {0} TDR recovered", _discoveryState.TdrRecoveryCount)
                    : "Automated discovery active";
                _heroStockVsTuned.AccentColor = DarkTheme.AccentCyan;
            }
            else if (hasCompleted && _discoveryState.Delta != null)
            {
                double perfPct = 100.0 + _discoveryState.Delta.PerfDeltaPct;
                _heroStockVsTuned.ValueText = string.Format(CultureInfo.InvariantCulture, "{0:F1}% Perf", perfPct);
                _heroStockVsTuned.SubText = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0:+0;-0;0}% W · {1:+0;-0;0}°C · {2}",
                    _discoveryState.Delta.PowerDeltaPct,
                    _discoveryState.Delta.TempDeltaC,
                    GpuGoalPreset.GetDisplayName(_discoveryState.GoalPreset));
                _heroStockVsTuned.AccentColor = DarkTheme.AccentGreen;
            }
            else if (_discoveryState != null && string.Equals(_discoveryState.Status, "ABORTED", StringComparison.OrdinalIgnoreCase))
            {
                _heroStockVsTuned.ValueText = "ABORTED";
                _heroStockVsTuned.SubText = !string.IsNullOrEmpty(_discoveryState.AbortReason)
                    ? _discoveryState.AbortReason
                    : "Discovery aborted — GPU reset to stock";
                _heroStockVsTuned.AccentColor = DarkTheme.AccentRed;
            }
            else if (_bootMeta != null && string.Equals(_bootMeta.Status, "CRASH_HOLD", StringComparison.OrdinalIgnoreCase))
            {
                _heroStockVsTuned.ValueText = "CRASH HOLD";
                _heroStockVsTuned.SubText = "Pre-commit guard held GPU at stock";
                _heroStockVsTuned.AccentColor = DarkTheme.AccentRed;
            }
            else
            {
                _heroStockVsTuned.ValueText = caps.VfUndervoltSupported ? "Ready to Tune" : "Probe Only";
                _heroStockVsTuned.SubText = caps.Detected
                    ? string.Format(CultureInfo.InvariantCulture, "{0} · Driver {1}", ShortGpuName(caps.GpuName), caps.DriverVersion)
                    : "NVIDIA NVML v1 required";
                _heroStockVsTuned.AccentColor = DarkTheme.AccentAmber;
            }
            _heroStockVsTuned.Invalidate();

            bool busy = (Thread.VolatileRead(ref _actionInFlight) != 0);

            // Goal preset & safety margin selection states
            _btnGoalSweetSpot.Selected = (_selectedGoalPreset == GpuGoalPreset.SweetSpot);
            _btnGoalQuiet.Selected = (_selectedGoalPreset == GpuGoalPreset.Quiet);
            _btnGoalMaxFps.Selected = (_selectedGoalPreset == GpuGoalPreset.MaxFps);
            _btnGoalSweetSpot.Enabled = !isRunning && !busy;
            _btnGoalQuiet.Enabled = !isRunning && !busy;
            _btnGoalMaxFps.Enabled = !isRunning && !busy;

            _btnMarginExact.Selected = (!_previewStockZero && _safetyMarginCoreMhz == 0);
            _btnMargin15.Selected = (!_previewStockZero && _safetyMarginCoreMhz == -15);
            _btnMargin30.Selected = (!_previewStockZero && _safetyMarginCoreMhz == -30);
            _btnMarginStock.Selected = _previewStockZero;
            _btnMarginExact.Enabled = !isRunning && !busy;
            _btnMargin15.Enabled = !isRunning && !busy;
            _btnMargin30.Enabled = !isRunning && !busy;
            _btnMarginStock.Enabled = !isRunning && !busy;

            // Profile selector & Start/Stop CTA
            _btnProfQuick.Selected = (_selectedTuneProfile == GpuTuneProfile.Quick);
            _btnProfStandard.Selected = (_selectedTuneProfile == GpuTuneProfile.Standard);
            _btnProfOvernight.Selected = (_selectedTuneProfile == GpuTuneProfile.Overnight);
            _btnProfQuick.Enabled = !isRunning && !busy;
            _btnProfStandard.Enabled = !isRunning && !busy;
            _btnProfOvernight.Enabled = !isRunning && !busy;

            if (isRunning)
            {
                _btnStartStopFinder.Text = "Stop GPU Finder";
                _btnStartStopFinder.AccentColor = DarkTheme.AccentRed;
                _btnStartStopFinder.Enabled = true;
            }
            else
            {
                _btnStartStopFinder.Text = "Start GPU Finder";
                _btnStartStopFinder.AccentColor = DarkTheme.AccentCyan;
                _btnStartStopFinder.Enabled = !busy && caps.VfUndervoltSupported;
            }

            // Manual stepper enablement
            bool manualEnabled = !isRunning && !busy && caps.VfUndervoltSupported;
            _btnCoreMinus.Enabled = manualEnabled;
            _btnCorePlus.Enabled = manualEnabled;
            _btnCapUnlock.Enabled = manualEnabled;
            _btnCapMinus.Enabled = manualEnabled;
            _btnCapPlus.Enabled = manualEnabled;
            _btnMemMinus.Enabled = manualEnabled;
            _btnMemPlus.Enabled = manualEnabled;
            _btnPwrMinus.Enabled = manualEnabled;
            _btnPwrPlus.Enabled = manualEnabled;
            _btnCapUnlock.Selected = !pending.MaxLockedClockMhz.HasValue;

            // Footer buttons (guard Save & Startup-enable while Stock 0 preview is active; allow disabling Startup if already ON)
            bool startupOn = _bootMeta != null && _bootMeta.Enabled;
            _btnApplyGpu.Enabled = !isRunning && !busy && caps.VfUndervoltSupported;
            _btnSaveProfile.Enabled = !isRunning && !busy && caps.Detected && !_previewStockZero;
            _btnResetStock.Enabled = !isRunning && !busy && caps.Detected;
            _btnStartupToggle.Enabled = !isRunning && !busy && caps.VfUndervoltSupported && (startupOn || !_previewStockZero);
            _btnStartupToggle.Selected = startupOn;
            _btnStartupToggle.AccentColor = startupOn ? DarkTheme.AccentGreen : DarkTheme.AccentCyan;

            _btnLoadSavedProfile.Enabled = !isRunning && !busy;
            _btnLoadSavedProfile.Text = _savedProfiles != null && _savedProfiles.Count > 0
                ? string.Format(CultureInfo.InvariantCulture, "Saved ({0})", _savedProfiles.Count)
                : "Load .uvgpu...";

            bool smartOn = _smartCfg != null && _smartCfg.Enabled;
            if (_btnSmartAutoToggle != null)
            {
                _btnSmartAutoToggle.Selected = smartOn;
                _btnSmartAutoToggle.AccentColor = smartOn ? DarkTheme.AccentGreen : DarkTheme.AccentCyan;
                _btnSmartAutoToggle.Enabled = !isRunning && !busy && (smartOn || caps.VfUndervoltSupported);
            }
            if (_btnSmartRules != null)
            {
                _btnSmartRules.Enabled = !busy;
            }

            if (smartOn && !_hasExplicitActionStatus && _smartStatus != null)
            {
                string tierTxt = string.IsNullOrEmpty(_smartStatus.ActiveTier) ? "Active" : _smartStatus.ActiveTier;
                string reasonTxt = string.IsNullOrEmpty(_smartStatus.RegimeReason) ? "Monitoring workload..." : _smartStatus.RegimeReason;
                _lblFooterStatus.Text = string.Format(CultureInfo.InvariantCulture, "Auto-Pilot: {0} · {1}", tierTxt, reasonTxt);
                _lblFooterStatus.ForeColor = string.Equals(_smartStatus.Status, "SAFE_HOLD", StringComparison.OrdinalIgnoreCase)
                    ? DarkTheme.AccentRed
                    : (string.Equals(_smartStatus.Status, "PAUSED_DISCOVERY", StringComparison.OrdinalIgnoreCase)
                        ? DarkTheme.AccentCyan
                        : DarkTheme.AccentGreen);
            }
            else
            {
                _lblFooterStatus.Text = _footerStatus;
                _lblFooterStatus.ForeColor = _footerStatusColor;
            }

            _goalCard.Invalidate();
            _mainCard.Invalidate();
        }

        private void PaintGoalCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle r = new Rectangle(0, 0, _goalCard.Width - 1, _goalCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 10);
                DarkTheme.DrawRoundedRect(g, bd, r, 10);
            }

            TextRenderer.DrawText(g, "TUNING GOAL", _microFont, new Rectangle(16, 17, 104, 20), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, "SAFETY MARGIN", _microFont, new Rectangle(16, 57, 104, 20), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            // Hardware chip pill top-right
            GpuCapabilities caps = (_liveCaps != null && _liveCaps.Detected)
                ? _liveCaps
                : (_discoveryState != null && _discoveryState.Hardware != null ? _discoveryState.Hardware : new GpuCapabilities());
            string hwChip = caps.Detected
                ? string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} · Driver {1} · {2}",
                    ShortGpuName(caps.GpuName),
                    string.IsNullOrEmpty(caps.DriverVersion) ? "—" : caps.DriverVersion,
                    caps.NvmlClockOffsetV1Supported ? "NVML v1" : "NVML")
                : "No NVIDIA GPU Detected";
            Rectangle chipRect = new Rectangle(728, 12, 296, 30);
            using (SolidBrush chipBg = new SolidBrush(Color.FromArgb(14, 24, 39)))
            using (Pen chipBd = new Pen(caps.VfUndervoltSupported ? Color.FromArgb(120, DarkTheme.AccentCyan) : DarkTheme.BorderBright, 1))
            {
                DarkTheme.FillRoundedRect(g, chipBg, chipRect, 7);
                DarkTheme.DrawRoundedRect(g, chipBd, chipRect, 7);
            }
            TextRenderer.DrawText(
                g,
                hwChip,
                _smallFont,
                new Rectangle(chipRect.X + 8, chipRect.Y, chipRect.Width - 16, chipRect.Height),
                caps.VfUndervoltSupported ? DarkTheme.AccentCyan : DarkTheme.TextMuted,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Subtle bottom-row vertical divider separating Safety Margin from Smart Auto-Pilot controls
            using (Pen divPen = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(divPen, 613, 54, 613, 80);
            }
        }

        private void PaintMainCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle r = new Rectangle(0, 0, _mainCard.Width - 1, _mainCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 10);
                DarkTheme.DrawRoundedRect(g, bd, r, 10);
            }

            // Column divider
            using (Pen div = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(div, 602, 14, 602, _mainCard.Height - 14);
            }

            // Left Header
            TextRenderer.DrawText(g, "Automated 5-Phase GPU Undervolt Finder", _sectionFont, new Rectangle(16, 12, 316, 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, "CUDA + Tensor + RT + D3D11 · Zero Afterburner", _smallFont, new Rectangle(332, 13, 256, 22), DarkTheme.TextMuted, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            // 5-Phase Pipeline Strip (y = 88..130)
            string[] phaseLabels = new string[] { "P0 Stock", "P1 V/F Sweep", "P2 Transients", "P3 GDDR7 Knee", "P4 Soak & A/B" };
            bool isRunning = _discoveryState != null && string.Equals(_discoveryState.Status, "RUNNING", StringComparison.OrdinalIgnoreCase);
            bool isCompleted = _discoveryState != null && string.Equals(_discoveryState.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
            int curIdx = _discoveryState != null ? _discoveryState.PhaseIndex : 0;

            int px = 16;
            int chipW = 109;
            for (int i = 0; i < phaseLabels.Length; i++)
            {
                Rectangle pr = new Rectangle(px, 88, chipW, 32);
                bool done = isCompleted || (isRunning && i < curIdx);
                bool active = isRunning && i == curIdx;

                Color fillC = done
                    ? Color.FromArgb(18, 44, 34)
                    : (active ? Color.FromArgb(16, 38, 58) : Color.FromArgb(14, 20, 32));
                Color borderC = done
                    ? DarkTheme.AccentGreen
                    : (active ? DarkTheme.AccentCyan : DarkTheme.Border);
                Color textC = done
                    ? DarkTheme.AccentGreen
                    : (active ? DarkTheme.AccentCyan : DarkTheme.TextSecondary);

                using (SolidBrush pb = new SolidBrush(fillC))
                using (Pen pp = new Pen(borderC, active ? 1.5f : 1.0f))
                {
                    DarkTheme.FillRoundedRect(g, pb, pr, 7);
                    DarkTheme.DrawRoundedRect(g, pp, pr, 7);
                }
                DarkTheme.DrawCenteredPillText(g, phaseLabels[i], _smallFont, pr, textC);
                px += chipW + 7;
            }

            // Progress bar (y = 130..138)
            double pct = _discoveryState != null ? _discoveryState.PercentComplete : 0.0;
            if (isCompleted) pct = 100.0;
            Rectangle track = new Rectangle(16, 130, 572, 8);
            using (SolidBrush tr = new SolidBrush(Color.FromArgb(15, 23, 38)))
            {
                DarkTheme.FillRoundedRect(g, tr, track, 4);
            }
            if (pct > 0.5)
            {
                int fillW = Math.Max(8, (int)Math.Round((track.Width * Math.Min(100.0, pct)) / 100.0));
                Rectangle fillRect = new Rectangle(track.X, track.Y, fillW, track.Height);
                Color barColor = isCompleted ? DarkTheme.AccentGreen : DarkTheme.AccentCyan;
                using (SolidBrush fb = new SolidBrush(barColor))
                {
                    DarkTheme.FillRoundedRect(g, fb, fillRect, 4);
                }
            }

            // Live Stage Label (y = 144..168)
            bool isAborted = _discoveryState != null && string.Equals(_discoveryState.Status, "ABORTED", StringComparison.OrdinalIgnoreCase);
            string stageText = (_discoveryState != null && !string.IsNullOrEmpty(_discoveryState.StageLabel))
                ? _discoveryState.StageLabel
                : "Ready — choose a Goal Preset above and click Start GPU Finder.";
            TextRenderer.DrawText(
                g,
                stageText,
                _smallFont,
                new Rectangle(16, 144, 572, 22),
                isAborted ? DarkTheme.AccentRed : (isRunning ? DarkTheme.AccentCyan : (isCompleted ? DarkTheme.AccentGreen : DarkTheme.TextSecondary)),
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Live Discovery Log / Pipeline Explainer Inset Box (y = 174..312)
            Rectangle logBox = new Rectangle(16, 174, 572, 138);
            using (SolidBrush lb = new SolidBrush(Color.FromArgb(12, 18, 29)))
            using (Pen lbd = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, lb, logBox, 8);
                DarkTheme.DrawRoundedRect(g, lbd, logBox, 8);
            }

            if (_discoveryState != null && _discoveryState.Steps != null && _discoveryState.Steps.Count > 0)
            {
                int maxLines = 5;
                int start = Math.Max(0, _discoveryState.Steps.Count - maxLines);
                int ly = logBox.Y + 8;
                for (int i = start; i < _discoveryState.Steps.Count; i++)
                {
                    GpuDiscoveryStepRecord rec = _discoveryState.Steps[i];
                    Color c = string.Equals(rec.Outcome, "PASS", StringComparison.OrdinalIgnoreCase)
                        ? DarkTheme.AccentGreen
                        : (string.Equals(rec.Outcome, "TDR_RECOVERED", StringComparison.OrdinalIgnoreCase) ||
                           string.Equals(rec.Outcome, "KNEE_DETECTED", StringComparison.OrdinalIgnoreCase)
                            ? DarkTheme.AccentAmber
                            : DarkTheme.TextSecondary);
                    string line = string.Format(
                        CultureInfo.InvariantCulture,
                        "[P{0} {1}] {2}",
                        rec.PhaseIndex,
                        rec.Outcome,
                        rec.Detail);
                    TextRenderer.DrawText(
                        g,
                        line,
                        _monoFont,
                        new Rectangle(logBox.X + 10, ly, logBox.Width - 20, 23),
                        c,
                        TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                    ly += 24;
                }
            }
            else
            {
                string[] overview = new string[]
                {
                    "P0 Stock Baseline  — Warm 3D + CUDA + GDDR7 reference (MHz, mV, W, °C, GB/s)",
                    "P1 Core V/F Sweep  — Shift + Cap (+45 -> +30 -> +15 MHz), zero-reboot TDR recovery",
                    "P2 Transient Gate  — Rapid P8 Idle <-> P0 100% pulses & clock-stretch check",
                    "P3 GDDR7 BW Knee   — +250 MHz steps, auto-stops on checksum or ECC retry dip",
                    "P4 Soak & A/B      — -15 MHz Core / -250 MHz Mem margin + .uvgpu.json + Startup"
                };
                int ly = logBox.Y + 10;
                for (int i = 0; i < overview.Length; i++)
                {
                    TextRenderer.DrawText(
                        g,
                        overview[i],
                        _smallFont,
                        new Rectangle(logBox.X + 12, ly, logBox.Width - 24, 22),
                        DarkTheme.TextSecondary,
                        TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                    ly += 24;
                }
            }

            // Right Column Header
            TextRenderer.DrawText(g, "Manual Fine-Tune", _sectionFont, new Rectangle(618, 12, 260, 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            GpuTuningSettings pending = GetEffectivePendingSettings();
            GpuCapabilities caps = (_liveCaps != null && _liveCaps.Detected)
                ? _liveCaps
                : (_discoveryState != null && _discoveryState.Hardware != null ? _discoveryState.Hardware : new GpuCapabilities());
            double defW = (caps.PowerLimitDefaultW.HasValue && caps.PowerLimitDefaultW.Value > 0) ? caps.PowerLimitDefaultW.Value : 360.0;

            string[] rowNames = new string[]
            {
                "Core V/F Offset",
                "Max Boost Cap",
                "GDDR7 Mem Offset",
                "Power Ceiling"
            };
            string[] rowVals = new string[]
            {
                string.Format(CultureInfo.InvariantCulture, "{0:+#;-#;0} MHz", pending.CoreClockOffsetMhz),
                pending.MaxLockedClockMhz.HasValue
                    ? string.Format(CultureInfo.InvariantCulture, "{0} MHz", pending.MaxLockedClockMhz.Value)
                    : "Unlocked",
                string.Format(CultureInfo.InvariantCulture, "{0:+#;-#;0} MHz", pending.MemClockOffsetMhz),
                string.Format(
                    CultureInfo.InvariantCulture,
                    "{0:F0} W ({1:F0}%)",
                    pending.PowerLimitWatts.HasValue ? pending.PowerLimitWatts.Value : defW,
                    pending.PowerLimitWatts.HasValue && defW > 0 ? (pending.PowerLimitWatts.Value / defW) * 100.0 : 100.0)
            };

            int[] rowYs = new int[] { 46, 88, 130, 172 };
            for (int i = 0; i < rowNames.Length; i++)
            {
                int ry = rowYs[i];
                TextRenderer.DrawText(g, rowNames[i], _bodyFont, new Rectangle(618, ry, 126, 30), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                Rectangle valBox = new Rectangle(860, ry, 106, 30);
                using (SolidBrush vb = new SolidBrush(Color.FromArgb(13, 20, 33)))
                using (Pen vbd = new Pen(DarkTheme.BorderBright, 1))
                {
                    DarkTheme.FillRoundedRect(g, vb, valBox, 6);
                    DarkTheme.DrawRoundedRect(g, vbd, valBox, 6);
                }
                DarkTheme.DrawCenteredPillText(g, rowVals[i], _monoBoldFont, valBox, _previewStockZero ? DarkTheme.AccentAmber : DarkTheme.TextPrimary);
            }

            // Right Column Bottom: Stock-vs-Tuned A/B Summary Box (y = 216..312)
            Rectangle abBox = new Rectangle(618, 216, 406, 96);
            bool hasAb = _discoveryState != null &&
                _discoveryState.Baseline != null && _discoveryState.Baseline.CoreClockMhz > 0 &&
                _discoveryState.Tuned != null && _discoveryState.Tuned.CoreClockMhz > 0;

            using (SolidBrush abBg = new SolidBrush(hasAb ? Color.FromArgb(12, 26, 24) : Color.FromArgb(12, 18, 29)))
            using (Pen abBd = new Pen(hasAb ? Color.FromArgb(140, DarkTheme.AccentGreen) : DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, abBg, abBox, 8);
                DarkTheme.DrawRoundedRect(g, abBd, abBox, 8);
            }

            TextRenderer.DrawText(
                g,
                "STOCK vs TUNED A/B",
                _microFont,
                new Rectangle(abBox.X + 12, abBox.Y + 7, 180, 16),
                hasAb ? DarkTheme.AccentGreen : DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            if (hasAb)
            {
                GpuMetricsSnapshot b = _discoveryState.Baseline;
                GpuMetricsSnapshot t = _discoveryState.Tuned;
                GpuDeltaSummary d = _discoveryState.Delta ?? GpuDeltaSummary.Compute(b, t);

                string stockLine = string.Format(CultureInfo.InvariantCulture, "STOCK  {0,4} MHz · {1,4:F0} mV · {2,3:F0} W · {3,2:F0}°C", b.CoreClockMhz, b.VoltageMv, b.PowerWatts, b.TempC);
                string tunedLine = string.Format(CultureInfo.InvariantCulture, "TUNED  {0,4} MHz · {1,4:F0} mV · {2,3:F0} W · {3,2:F0}°C", t.CoreClockMhz, t.VoltageMv, t.PowerWatts, t.TempC);
                string deltaLine = string.Format(
                    CultureInfo.InvariantCulture,
                    "DELTA  {0:+0;-0;0} mV · {1:+0;-0;0} W ({2:+0;-0;0}%) · {3:+0;-0;0}°C · {4:F1}% Perf",
                    d.VoltageDeltaMv, d.PowerDeltaWatts, d.PowerDeltaPct, d.TempDeltaC, 100.0 + d.PerfDeltaPct);

                TextRenderer.DrawText(g, stockLine, _monoFont, new Rectangle(abBox.X + 12, abBox.Y + 26, abBox.Width - 24, 20), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, tunedLine, _monoFont, new Rectangle(abBox.X + 12, abBox.Y + 47, abBox.Width - 24, 20), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(g, deltaLine, _monoBoldFont, new Rectangle(abBox.X + 12, abBox.Y + 69, abBox.Width - 24, 21), DarkTheme.AccentGreen, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            }
            else
            {
                TextRenderer.DrawText(
                    g,
                    "Run Start GPU Finder to benchmark stock vs tuned MHz, mV, Watts, °C, and % performance — or fine-tune offsets manually above.",
                    _smallFont,
                    new Rectangle(abBox.X + 12, abBox.Y + 28, abBox.Width - 24, 58),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.Left | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
            }
        }

        private void OnStartStopFinderClicked(object sender, EventArgs e)
        {
            bool isRunning = _discoveryState != null && string.Equals(_discoveryState.Status, "RUNNING", StringComparison.OrdinalIgnoreCase);
            if (isRunning)
            {
                GpuStateService.RequestStopDiscovery(_stateDir);
                SetFooterStatus("Stop signal sent — resetting GPU to stock cleanly...", DarkTheme.AccentAmber);
                return;
            }

            int safetyMem = _safetyMarginCoreMhz == 0 ? 0 : (_safetyMarginCoreMhz <= -30 ? -500 : -250);
            string args = string.Format(
                CultureInfo.InvariantCulture,
                "--gpu-finder --goal {0} --profile {1} --safety-core {2} --safety-mem {3} --state-dir \"{4}\" --profiles-dir \"{5}\" --logs-dir \"{6}\"",
                _selectedGoalPreset,
                _selectedTuneProfile,
                _safetyMarginCoreMhz,
                safetyMem,
                _stateDir.TrimEnd('\\', '/'),
                _profilesDir.TrimEnd('\\', '/'),
                _logsDir.TrimEnd('\\', '/'));

            SetFooterStatus("Launching elevated 5-phase GPU Undervolt Finder...", DarkTheme.AccentCyan);
            int code;
            string err;
            bool started = GpuStateService.LaunchElevatedGpuCommand(_repoRoot, args, false, out code, out err);
            if (!started)
            {
                SetFooterStatus("Could not start GPU Finder: " + err, DarkTheme.AccentAmber);
            }
            else
            {
                SetFooterStatus("5-Phase GPU Discovery running (" + GpuGoalPreset.GetDisplayName(_selectedGoalPreset) + " · " + _selectedTuneProfile + ")...", DarkTheme.AccentCyan);
            }
        }

        private void OnApplyGpuClicked(object sender, EventArgs e)
        {
            if (_previewStockZero)
            {
                ExecuteResetToStockAsync(true);
                return;
            }
            GpuTuningSettings s = GetEffectivePendingSettings();
            if (Interlocked.CompareExchange(ref _actionInFlight, 1, 0) != 0) return;
            BindUi();

            string args = string.Format(
                CultureInfo.InvariantCulture,
                "--gpu-apply --core {0} --cap {1} --mem {2} --power {3:F1} --state-dir \"{4}\"",
                s.CoreClockOffsetMhz,
                s.MaxLockedClockMhz.HasValue ? s.MaxLockedClockMhz.Value : 0,
                s.MemClockOffsetMhz,
                s.PowerLimitWatts.HasValue ? s.PowerLimitWatts.Value : 0.0,
                _stateDir.TrimEnd('\\', '/'));

            SetFooterStatus("Applying V/F curve to live GPU (with pre-commit guard)...", DarkTheme.AccentCyan);
            ThreadPool.QueueUserWorkItem(delegate
            {
                int code = -1;
                string err = string.Empty;
                bool ok = false;
                try
                {
                    ok = GpuStateService.LaunchElevatedGpuCommand(_repoRoot, args, true, out code, out err);
                }
                finally
                {
                    Interlocked.Exchange(ref _actionInFlight, 0);
                }
                if (IsHandleCreated && !IsDisposed)
                {
                    BeginInvoke((MethodInvoker)delegate
                    {
                        if (ok)
                        {
                            _btnApplyGpu.ShowTransientFeedback("✓ Applied", DarkTheme.AccentGreen, 1600);
                            SetFooterStatus(
                                string.Format(
                                    CultureInfo.InvariantCulture,
                                    "Applied live: Core {0:+#;-#;0} MHz · Cap {1} · Mem {2:+#;-#;0} MHz.",
                                    s.CoreClockOffsetMhz,
                                    s.MaxLockedClockMhz.HasValue ? s.MaxLockedClockMhz.Value + " MHz" : "Unlocked",
                                    s.MemClockOffsetMhz),
                                DarkTheme.AccentGreen);
                            RefreshFromDiskAndHardwareAsync(true);
                        }
                        else
                        {
                            SetFooterStatus("GPU apply failed: " + (string.IsNullOrEmpty(err) ? "exit code " + code : err), DarkTheme.AccentRed);
                            BindUi();
                        }
                    });
                }
            });
        }

        private void OnToggleGpuStartupClicked(object sender, EventArgs e)
        {
            bool currentlyOn = _bootMeta != null && _bootMeta.Enabled;
            if (!currentlyOn && _previewStockZero)
            {
                SetFooterStatus("Select a tuned margin (+0 / -15 / -30) before enabling GPU Startup Auto-Apply.", DarkTheme.AccentAmber);
                return;
            }
            if (Interlocked.CompareExchange(ref _actionInFlight, 1, 0) != 0) return;
            BindUi();

            GpuTuningSettings s = GetEffectivePendingSettings();
            string cleanStateDir = _stateDir.TrimEnd('\\', '/');
            string args;
            if (currentlyOn)
            {
                args = string.Format(CultureInfo.InvariantCulture, "--gpu-startup-uninstall --state-dir \"{0}\"", cleanStateDir);
                SetFooterStatus("Disabling GPU Startup Auto-Apply...", DarkTheme.AccentAmber);
            }
            else
            {
                string profName = (_discoveryState != null && !string.IsNullOrEmpty(_discoveryState.ActiveProfileName))
                    ? _discoveryState.ActiveProfileName
                    : GpuGoalPreset.GetDisplayName(_selectedGoalPreset);
                profName = (profName ?? string.Empty).Replace("\"", string.Empty).Replace("\\", string.Empty).Replace("\r", string.Empty).Replace("\n", string.Empty).Trim();
                if (profName.Length > 96) profName = profName.Substring(0, 96).Trim();
                if (string.IsNullOrEmpty(profName)) profName = _selectedGoalPreset;
                string profPath = (_discoveryState != null && !string.IsNullOrEmpty(_discoveryState.ActiveProfilePath))
                    ? _discoveryState.ActiveProfilePath.Replace("\"", string.Empty).Replace("\r", string.Empty).Replace("\n", string.Empty).TrimEnd('\\', '/')
                    : string.Empty;
                args = string.Format(
                    CultureInfo.InvariantCulture,
                    "--gpu-startup-install --core {0} --cap {1} --mem {2} --power {3:F1} --goal {4} --name \"{5}\" --profile-path \"{6}\" --state-dir \"{7}\"",
                    s.CoreClockOffsetMhz,
                    s.MaxLockedClockMhz.HasValue ? s.MaxLockedClockMhz.Value : 0,
                    s.MemClockOffsetMhz,
                    s.PowerLimitWatts.HasValue ? s.PowerLimitWatts.Value : 0.0,
                    _selectedGoalPreset,
                    profName,
                    profPath,
                    cleanStateDir);
                SetFooterStatus("Installing silent GPU Startup Auto-Apply (pre-commit guard armed)...", DarkTheme.AccentCyan);
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                int code = -1;
                string err = string.Empty;
                bool ok = false;
                try
                {
                    ok = GpuStateService.LaunchElevatedGpuCommand(_repoRoot, args, true, out code, out err);
                }
                finally
                {
                    Interlocked.Exchange(ref _actionInFlight, 0);
                }
                if (IsHandleCreated && !IsDisposed)
                {
                    BeginInvoke((MethodInvoker)delegate
                    {
                        if (ok)
                        {
                            SetFooterStatus(
                                currentlyOn
                                    ? "GPU Startup Auto-Apply disabled (CPU boot curve untouched)."
                                    : "GPU Startup Auto-Apply active (silent startup + pre-commit crash guard).",
                                currentlyOn ? DarkTheme.AccentAmber : DarkTheme.AccentGreen);
                            RefreshFromDiskAndHardwareAsync(false);
                        }
                        else
                        {
                            SetFooterStatus("Startup toggle failed: " + (string.IsNullOrEmpty(err) ? "exit code " + code : err), DarkTheme.AccentRed);
                            BindUi();
                        }
                    });
                }
            });
        }

        private void OnSaveGpuProfileClicked(object sender, EventArgs e)
        {
            if (_previewStockZero)
            {
                SetFooterStatus("Select a tuned margin (+0 / -15 / -30) before saving a .uvgpu.json profile.", DarkTheme.AccentAmber);
                return;
            }
            try
            {
                GpuCapabilities caps = (_liveCaps != null && _liveCaps.Detected) ? _liveCaps : (_discoveryState != null ? _discoveryState.Hardware : new GpuCapabilities());
                GpuTuningSettings s = GetEffectivePendingSettings();
                string name = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} {1} ({2:+#;-#;0}MHz)",
                    ShortGpuName(caps.GpuName),
                    GpuGoalPreset.GetDisplayName(_selectedGoalPreset),
                    s.CoreClockOffsetMhz);

                GpuProfileEntry saved = GpuStateService.SaveGpuProfile(
                    _profilesDir,
                    name,
                    _selectedGoalPreset,
                    caps,
                    s,
                    _discoveryState != null ? _discoveryState.Baseline : null,
                    _discoveryState != null ? _discoveryState.Tuned : null,
                    _safetyMarginCoreMhz,
                    _safetyMarginCoreMhz == 0 ? 0 : (_safetyMarginCoreMhz <= -30 ? -500 : -250),
                    "Saved from Undervolty Windows GPU tab",
                    string.Empty);

                _savedProfiles = GpuStateService.ListGpuProfiles(_profilesDir);
                _btnSaveProfile.ShowTransientFeedback("✓ Saved", DarkTheme.AccentGreen, 1400);
                SetFooterStatus("Saved " + Path.GetFileName(saved.FilePath), DarkTheme.AccentGreen);
                BindUi();
            }
            catch (Exception ex)
            {
                SetFooterStatus("Save failed: " + ex.Message, DarkTheme.AccentRed);
            }
        }

        internal void ApplyResetCompletedUiStateForTest(bool preserveTunedValues)
        {
            ApplyResetCompletedUiState(preserveTunedValues);
        }

        private void ApplyResetCompletedUiState(bool preserveTunedValues)
        {
            _previewStockZero = true;
            if (!preserveTunedValues)
            {
                _manualEdited = true;
                _manualCoreOffsetMhz = 0;
                _manualMaxLockedClockMhz = null;
                _manualMemOffsetMhz = 0;
                GpuCapabilities caps = (_liveCaps != null && _liveCaps.Detected)
                    ? _liveCaps
                    : (_discoveryState != null ? _discoveryState.Hardware : null);
                if (caps != null && caps.PowerLimitDefaultW.HasValue)
                {
                    _manualPowerLimitWatts = caps.PowerLimitDefaultW.Value;
                }
            }
            if (preserveTunedValues)
            {
                _btnApplyGpu.ShowTransientFeedback("✓ Paused 0", DarkTheme.AccentAmber, 1600);
                SetFooterStatus("Paused live GPU at factory stock (0 / 0 — tuned values kept).", DarkTheme.AccentAmber);
            }
            else
            {
                _btnResetStock.ShowTransientFeedback("✓ Stock", DarkTheme.AccentGreen, 1400);
                SetFooterStatus("GPU reset to factory stock (0 / 0, unlocked clocks, default power).", DarkTheme.AccentGreen);
            }
            BindUi();
        }

        private void ExecuteResetToStockAsync(bool preserveTunedValues)
        {
            if (Interlocked.CompareExchange(ref _actionInFlight, 1, 0) != 0) return;
            BindUi();
            string args = string.Format(CultureInfo.InvariantCulture, "--gpu-reset --state-dir \"{0}\"", _stateDir.TrimEnd('\\', '/'));
            SetFooterStatus(
                preserveTunedValues
                    ? "Pausing live GPU at factory stock (0 / 0)..."
                    : "Resetting GPU clocks & power limit to factory stock...",
                DarkTheme.AccentAmber);
            ThreadPool.QueueUserWorkItem(delegate
            {
                int code = -1;
                string err = string.Empty;
                bool ok = false;
                try
                {
                    ok = GpuStateService.LaunchElevatedGpuCommand(_repoRoot, args, true, out code, out err);
                }
                finally
                {
                    Interlocked.Exchange(ref _actionInFlight, 0);
                }
                if (IsHandleCreated && !IsDisposed)
                {
                    BeginInvoke((MethodInvoker)delegate
                    {
                        if (ok)
                        {
                            ApplyResetCompletedUiState(preserveTunedValues);
                            RefreshFromDiskAndHardwareAsync(true);
                        }
                        else
                        {
                            SetFooterStatus("Reset failed: " + (string.IsNullOrEmpty(err) ? "exit code " + code : err), DarkTheme.AccentRed);
                            BindUi();
                        }
                    });
                }
            });
        }

        private void OnResetStockClicked(object sender, EventArgs e)
        {
            ExecuteResetToStockAsync(false);
        }

        private void OnLoadSavedProfileClicked(object sender, EventArgs e)
        {
            using (OpenFileDialog ofd = new OpenFileDialog())
            {
                ofd.Title = "Load Undervolty GPU Profile (.uvgpu.json)";
                ofd.Filter = "Undervolty GPU Profiles (*.uvgpu.json)|*.uvgpu.json|JSON Files (*.json)|*.json";
                string gpuDir = GpuStateService.GetGpuProfilesDir(_profilesDir);
                if (Directory.Exists(gpuDir)) ofd.InitialDirectory = gpuDir;
                if (ofd.ShowDialog(this) == DialogResult.OK)
                {
                    GpuProfileEntry prof = GpuStateService.LoadGpuProfile(ofd.FileName);
                    if (prof != null)
                    {
                        _selectedGoalPreset = GpuGoalPreset.Normalize(prof.GoalPreset);
                        _previewStockZero = false;
                        _manualEdited = true;
                        _manualCoreOffsetMhz = prof.CoreClockOffsetMhz;
                        _manualMaxLockedClockMhz = prof.MaxLockedClockMhz;
                        _manualMemOffsetMhz = prof.MemClockOffsetMhz;
                        if (prof.PowerLimitWatts.HasValue && prof.PowerLimitWatts.Value > 0)
                        {
                            _manualPowerLimitWatts = prof.PowerLimitWatts.Value;
                        }
                        SetFooterStatus("Loaded profile '" + prof.Name + "' — click Apply to GPU to activate.", DarkTheme.AccentCyan);
                        BindUi();
                    }
                }
            }
        }

        public void OpenSmartSwitcherRulesDialog()
        {
            using (GpuSmartSwitcherDialog dlg = new GpuSmartSwitcherDialog(_stateDir, _profilesDir, _savedProfiles))
            {
                if (dlg.ShowDialog(FindForm()) == DialogResult.OK)
                {
                    _smartCfg = GpuSmartSwitcherService.LoadConfig(_stateDir);
                    _smartStatus = GpuSmartSwitcherService.LoadStatus(_stateDir);
                    SetFooterStatus("Smart Auto-Pilot tier mappings & app rules saved (zero UAC).", DarkTheme.AccentGreen);
                    BindUi();
                }
            }
        }

        private void OnSmartRulesClicked(object sender, EventArgs e)
        {
            OpenSmartSwitcherRulesDialog();
        }

        private void OnToggleSmartAutoPilotClicked(object sender, EventArgs e)
        {
            bool currentlyOn = _smartCfg != null && _smartCfg.Enabled;
            if (Interlocked.CompareExchange(ref _actionInFlight, 1, 0) != 0) return;
            BindUi();

            string cleanStateDir = _stateDir.TrimEnd('\\', '/');
            string cleanProfilesDir = _profilesDir.TrimEnd('\\', '/');
            string args = currentlyOn
                ? string.Format(CultureInfo.InvariantCulture, "--gpu-smart-disable --state-dir \"{0}\"", cleanStateDir)
                : string.Format(CultureInfo.InvariantCulture, "--gpu-smart-enable --state-dir \"{0}\" --profiles-dir \"{1}\"", cleanStateDir, cleanProfilesDir);

            SetFooterStatus(
                currentlyOn
                    ? "Disabling GPU Smart Auto-Pilot..."
                    : "Enabling GPU Smart Auto-Pilot (zero-UAC silent daemon + AtLogOn task)...",
                currentlyOn ? DarkTheme.AccentAmber : DarkTheme.AccentCyan);

            ThreadPool.QueueUserWorkItem(delegate
            {
                int code = -1;
                string err = string.Empty;
                bool ok = false;
                try
                {
                    ok = GpuStateService.LaunchElevatedGpuCommand(_repoRoot, args, true, out code, out err);
                }
                finally
                {
                    Interlocked.Exchange(ref _actionInFlight, 0);
                }
                if (IsHandleCreated && !IsDisposed)
                {
                    BeginInvoke((MethodInvoker)delegate
                    {
                        if (ok)
                        {
                            _hasExplicitActionStatus = false;
                            SetFooterStatus(
                                currentlyOn
                                    ? "GPU Smart Auto-Pilot disabled."
                                    : "GPU Smart Auto-Pilot active (auto-switching Quiet / Sweet-Spot / Max FPS).",
                                currentlyOn ? DarkTheme.AccentAmber : DarkTheme.AccentGreen);
                            _hasExplicitActionStatus = currentlyOn;
                            RefreshFromDiskAndHardwareAsync(false);
                        }
                        else
                        {
                            SetFooterStatus("Smart Auto-Pilot toggle failed: " + (string.IsNullOrEmpty(err) ? "exit code " + code : err), DarkTheme.AccentRed);
                            BindUi();
                        }
                    });
                }
            });
        }

        private void SetFooterStatus(string text, Color color)
        {
            _hasExplicitActionStatus = true;
            _footerStatus = text ?? string.Empty;
            _footerStatusColor = color;
            if (_lblFooterStatus != null)
            {
                _lblFooterStatus.Text = _footerStatus;
                _lblFooterStatus.ForeColor = _footerStatusColor;
            }
        }

        private static string ShortGpuName(string name)
        {
            if (string.IsNullOrEmpty(name)) return "GPU";
            string s = name.Replace("NVIDIA GeForce ", string.Empty).Replace("NVIDIA ", string.Empty).Trim();
            return s.Length > 0 ? s : "GPU";
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                _sectionFont.Dispose();
                _bodyFont.Dispose();
                _smallFont.Dispose();
                _microFont.Dispose();
                _monoFont.Dispose();
                _monoBoldFont.Dispose();
                _btnFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
