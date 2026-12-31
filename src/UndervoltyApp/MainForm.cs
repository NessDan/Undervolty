using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace Undervolty.App
{
    public sealed class MainForm : Form
    {
        private readonly string _repoRoot;
        private readonly string _stateDirOverride;
        private readonly bool _allowSampleFallback;
        private readonly bool _hideOnClose;

        private AppSnapshot _snapshot;
        private bool _isGpuRunActive;
        private string _gpuRunBadgeText;
        private int _activeTab;
        private int _pendingSafetyAddCo;
        private bool _previewStockZero;
        private readonly Dictionary<int, int> _pendingCoreAdjust;
        private string _selectedTuneProfile;
        private bool _deepenMode;
        private bool _resumeInterruptedMode;
        private bool _useSmartVfSeed;
        private double _previewBclkMhz;
        private bool _previewBclkUserAdjusted;
        private UiPreferences _uiPrefs;
        private bool _restoringFromTray;
        private bool _isExitRequested;
        private string _statusMessage;
        private Color _statusMessageColor;
        private bool _appliedInCurrentSession;
        private bool _hasCustomActionStatus;
        private bool _tuneBannerOpensBiosGuide;
        private string _tab1TransientBannerText;
        private Color _tab1TransientBannerColor;
        private System.Windows.Forms.Timer _tab1BannerTimer;
        private string _vaultStatusMessage;
        private Color _vaultStatusColor;
        private bool _cloudBusy;
        private bool _portableScanStarted;
        private List<PortableFolderCandidate> _detectedPortableFolders;
        private List<CloudVaultProfile> _fetchedCloudProfiles;
        private bool _hasQueriedCloud;
        private bool _isGuidedSetupVisible;
        private int _wizardStep;
        private string _onboardingSelectedProfile;
        private bool _wizardExistingStartFresh;
        private bool _wizardExistingModeOverridden;
        private string _lastWizardTuneKey;
        private bool _sessionSkippedCpuUpgrade;
        private bool _freshBannerOpensUpgradeWizard;
        private bool _tab3ShowingHistory;

        private readonly System.Windows.Forms.Timer _refreshTimer;
        private Icon _ownedWindowIcon;
        private Bitmap _headerBoltBmp;

        // Cached fonts (disposed cleanly)
        private readonly Font _brandTitleFont;
        private readonly Font _brandSubFont;
        private readonly Font _badgeFont;
        private readonly Font _sectionTitleFont;
        private readonly Font _bodyFont;
        private readonly Font _smallFont;
        private readonly Font _monoFont;
        private readonly Font _btnFont;
        private readonly Font _wizardTitleFont;
        private readonly Font _wizardSubFont;
        private readonly Font _wizardCtaFont;
        private readonly Font _simpleHeroPctFont;

        // Top nav controls
        private DoubleBufferedPanel _rootPanel;
        private DoubleBufferedPanel _headerPanel;
        private SetupGuidePillButton _btnSetupGuide;
        private ExperienceModeToggle _experienceToggle;
        private PillButton _btnWizardSkip;
        private PillButton _tabBtn0;
        private PillButton _tabBtn1;
        private PillButton _tabBtnGpu;
        private PillButton _tabBtn2;
        private PillButton _tabBtn3;
        private PillButton _btnQuickWeb;
        private Label _lblNavContext;
        private DoubleBufferedPanel _transientInstallBanner;
        private Label _lblTransientBanner;
        private PillButton _btnInstallToPc;
        private DoubleBufferedPanel _usbImportBanner;
        private Label _lblUsbBanner;
        private PillButton _btnUsbImportApply;
        private PillButton _btnUsbDismiss;
        private UsbTuneCandidate _detectedUsbTune;
        private int _usbScanInFlight;
        private ulong _lastUsbScanTick;
        private bool _usbBannerTestOverride;
        private bool _usbBannerActive;
        private readonly object _telemetrySyncLock = new object();
        private readonly HashSet<string> _telemetrySubmittedKeys = new HashSet<string>(StringComparer.Ordinal);
        private int _telemetrySyncInFlight;

        // 3-Step First-Run Wizard & Tab containers
        private DoubleBufferedPanel _onboardingPanel;
        private DoubleBufferedPanel _wizardStep1Panel;
        private DoubleBufferedPanel _wizardStep2Panel;
        private DoubleBufferedPanel _wizardStep3Panel;
        private GuidedSetupControl _guidedSetupControl;
        private PillButton _btnWizardStep1Primary;
        private WizardBiosGuideControl _wizardBiosGuide;
        private DoubleBufferedPanel _onboardingQrCard;
        private QrDisplayControl _onboardingQrDisplay;
        private Label _lblOnboardingQrUrl;
        private PillButton _btnOnboardingCopyQr;
        private string _currentOnboardingQrPayload;
        private PillButton _btnWizardStep2Back;
        private PillButton _btnWizardStep2Verify;
        private PillButton _btnWizardStep2Next;
        private bool _pdhBoostProbeStarted;
        private PillButton _btnWizardModeDeepen;
        private PillButton _btnWizardModeFresh;
        private WizardTimeSpanCard[] _wizardTimeCards;
        private PillButton _btnOnboardingStart;
        private PillButton _btnOnboardingKeepCurrent;
        private PillButton _btnWizardStep3Back;

        private DoubleBufferedPanel _tab0Panel;
        private DoubleBufferedPanel _tab1Panel;
        private DoubleBufferedPanel _tab2Panel;
        private DoubleBufferedPanel _tab3Panel;
        private GpuTabControl _tabGpuPanel;

        // Tab 0 controls
        private HeroMetricCard _heroCoAvg;
        private HeroMetricCard _heroStartup;
        private HeroMetricCard _heroThermal;
        private HeroMetricCard _heroProfile;
        private DoubleBufferedPanel _dialCard;
        private PillButton _btnSimpleMakeSafer;
        private PillButton _btnSimpleResetSafe;
        private DoubleBufferedPanel _freshRestoreBanner;
        private Label _lblFreshTitle;
        private Label _lblFreshSub;
        private PillButton _btnFreshCheckCloud;
        private PillButton _btnFreshImport;
        private DoubleBufferedPanel _abortedBanner;
        private bool _abortedBannerActive;
        private Label _lblAbortedTitle;
        private Label _lblAbortedSub;
        private PillButton _btnAbortedOpenVault;
        private PillButton _btnAbortedOpenTune;
        private PillButton[] _dialButtons;
        private PillButton _btnDialStock;
        private PillButton _btnResetNudges;
        private PillButton _btnPptUnlock;
        private CoreMatrixControl _coreMatrix;
        private PillButton _btnApplyCurve;
        private PillButton _btnToggleStartup;
        private PillButton _btnQuickSaveProfile;
        private PillButton _btnResetWindows;
        private PillButton _btnReviewCrash;
        private Label _lblFooterStatus;

        // Tab 2 (Profiles & Cloud) controls
        private DoubleBufferedPanel _vaultActionCard;
        private PillButton _btnVaultSaveCurrent;
        private PillButton _btnVaultView;
        private PillButton _btnVaultImport;
        private PillButton _btnVaultExport;
        private PillButton _btnVaultUsb;
        private PillButton _btnVaultRefresh;
        private ProfileVaultControl _profileVaultControl;
        private DoubleBufferedPanel _cloudVaultCard;
        private PillButton _btnCloudConsentToggle;
        private Label _lblVaultStatus;
        private PillButton _btnCloudCheck;
        private PillButton _btnCloudSyncAll;
        private PillButton _btnCloudDelete;
        private CloudBackupsListControl _cloudBackupsList;

        // Tab 1 controls
        private DoubleBufferedPanel _tuneBannerPanel;
        private Label _lblTuneBanner;
        private DoubleBufferedPanel _simpleTuneHeaderPanel;
        private PillButton _btnSimpleModeDeepen;
        private PillButton _btnSimpleModeFresh;
        private SpeedProfileCard[] _speedCards;
        private DoubleBufferedPanel _siliconVfCard;
        private PillButton _btnVfBclkMinus;
        private PillButton _btnVfBclkLive;
        private PillButton _btnVfBclkPlus;
        private PillButton _btnVfSweetSpot;
        private PillButton _btnSmartSeedToggle;
        private DoubleBufferedPanel _tuneOptionsCard;
        private PillButton _btnModeDeepen;
        private PillButton _btnModeFresh;
        private PillButton _btnRunAbBench;
        private PillButton _btnLaunchTune;
        private PillButton _btnStopRun;
        private PillButton _btnOpenWebCharts;
        private DoubleBufferedPanel _simpleTuneCtaCard;
        private PillButton _btnSimpleLaunchTune;
        private DoubleBufferedPanel _liveProgressCard;
        private PillButton _btnSimpleStopRun;
        private bool _simpleStopRequested;
        private ListBox _eventsListBox;
        private DoubleBufferedPanel _lanQrCard;
        private QrDisplayControl _lanQrDisplay;
        private Label _lblLanQrUrl;
        private PillButton _btnCopyLanQrUrl;
        private string _currentLanQrUrl;

        // Tab 3 (BIOS Guide / BIOS & Unlocks) controls
        private BiosBreadcrumbCard _biosBreadcrumbCard;
        private PillButton _btnCopyBios;
        private PillButton _btnOpenOfflineReport;
        private DoubleBufferedPanel _qrCard;
        private Label _lblQrTitle;
        private Label _lblQrSub;
        private QrDisplayControl _qrDisplay;
        private Label _lblQrCaption;
        private PillButton _btnCopyQrUrl;
        private string _currentQrPayload;
        private Label _lblTab3BottomTitle;
        private Label _lblTab3BottomHw;
        private Am5UnlocksControl _am5UnlocksControl;
        private PillButton _btnVerifyRamImc;
        private PillButton _btnTab3ShowUnlocks;
        private PillButton _btnTab3ShowHistory;
        private TuneHistoryControl _historyControl;

        public event EventHandler<AppSnapshot> SnapshotRefreshed;
        public event EventHandler<UiPreferences> UiPreferencesChanged;

        public AppSnapshot CurrentSnapshot
        {
            get { return _snapshot; }
        }

        public UiPreferences CurrentUiPreferences
        {
            get { return _uiPrefs; }
        }

        public bool HasLanQrMatrix
        {
            get { return _lanQrDisplay != null && _lanQrDisplay.HasMatrix; }
        }

        public bool IsRunAbBenchEnabled
        {
            get { return _btnRunAbBench != null && _btnRunAbBench.Enabled; }
        }

        public string RunAbBenchButtonText
        {
            get { return _btnRunAbBench != null ? _btnRunAbBench.Text : string.Empty; }
        }

        public string HeroCoAvgSubText
        {
            get { return _heroCoAvg != null ? _heroCoAvg.SubText : string.Empty; }
        }

        internal int Tab0PaintCountForTest
        {
            get { return _tab0Panel != null ? _tab0Panel.PaintCount : 0; }
        }

        internal Rectangle Tab0PaintedClipUnionForTest
        {
            get { return _tab0Panel != null ? _tab0Panel.PaintedClipUnion : Rectangle.Empty; }
        }

        internal void ResetTab0PaintTrackingForTest()
        {
            if (_tab0Panel != null) _tab0Panel.ResetPaintTracking();
        }

        public string HeroProfileSubText
        {
            get { return _heroProfile != null ? _heroProfile.SubText : string.Empty; }
        }

        internal WizardBiosGuideControl WizardBiosGuideForTest
        {
            get { return _wizardBiosGuide; }
        }

        internal Am5UnlocksControl Am5UnlocksForTest
        {
            get { return _am5UnlocksControl; }
        }

        internal GpuTabControl GpuTabForTest
        {
            get { return _tabGpuPanel; }
        }

        internal bool IsGpuNavTabVisibleForTest
        {
            get { return _tabBtnGpu != null && _tabBtnGpu.Visible; }
        }

        internal bool IsGpuPanelVisibleForTest
        {
            get { return _tabGpuPanel != null && _tabGpuPanel.Visible; }
        }

        internal Rectangle NavContextBoundsForTest
        {
            get { return _lblNavContext != null ? _lblNavContext.Bounds : Rectangle.Empty; }
        }

        internal Rectangle[] NavTabBoundsInVisualOrderForTest
        {
            get
            {
                return new Rectangle[]
                {
                    _tabBtn0 != null ? _tabBtn0.Bounds : Rectangle.Empty,
                    _tabBtn1 != null ? _tabBtn1.Bounds : Rectangle.Empty,
                    _tabBtnGpu != null ? _tabBtnGpu.Bounds : Rectangle.Empty,
                    _tabBtn2 != null ? _tabBtn2.Bounds : Rectangle.Empty,
                    _tabBtn3 != null ? _tabBtn3.Bounds : Rectangle.Empty
                };
            }
        }

        public bool IsResumeInterruptedSelected
        {
            get { return _resumeInterruptedMode && CanResumeSelectedProfile(); }
        }

        public string LaunchButtonText
        {
            get
            {
                if (!IsExpertMode() && _btnSimpleLaunchTune != null)
                {
                    return _btnSimpleLaunchTune.Text;
                }
                return _btnLaunchTune != null ? _btnLaunchTune.Text : string.Empty;
            }
        }

        public bool SimpleDeepenButtonSelected
        {
            get { return _btnSimpleModeDeepen != null && _btnSimpleModeDeepen.Selected; }
        }

        public bool SimpleFreshButtonSelected
        {
            get { return _btnSimpleModeFresh != null && _btnSimpleModeFresh.Selected; }
        }

        public bool IsSimpleTuneIdleLayout
        {
            get
            {
                return !IsExpertMode() &&
                    _snapshot != null &&
                    !_snapshot.IsRunActive &&
                    _simpleTuneCtaCard != null &&
                    (!Visible || (_simpleTuneCtaCard.Visible && _eventsListBox != null && !_eventsListBox.Visible));
            }
        }

        public bool IsSimpleTuneRunningLayout
        {
            get
            {
                return !IsExpertMode() &&
                    _snapshot != null &&
                    _snapshot.IsRunActive &&
                    _liveProgressCard != null &&
                    (!Visible || (_liveProgressCard.Visible && _eventsListBox != null && !_eventsListBox.Visible && _btnSimpleStopRun != null && _btnSimpleStopRun.Visible));
            }
        }

        public bool IsSimpleProfilesLayout
        {
            get
            {
                return !IsExpertMode() &&
                    _profileVaultControl != null &&
                    _profileVaultControl.SimpleMode &&
                    (!Visible || (_btnVaultImport != null && _btnVaultImport.Visible && _btnVaultExport != null && !_btnVaultExport.Visible && _cloudBackupsList != null && !_cloudBackupsList.Visible));
            }
        }

        public void SelectStartFreshMode()
        {
            _deepenMode = false;
            _resumeInterruptedMode = false;
            BindTab1();
        }

        public void SetSimpleTuneModeForTest(bool startFresh)
        {
            if (startFresh)
            {
                _deepenMode = false;
                _resumeInterruptedMode = false;
                if (_snapshot != null && _snapshot.State != null && StateService.GetProfileRank(_snapshot.State.ProfileName) >= 1)
                {
                    _selectedTuneProfile = _snapshot.State.ProfileName;
                }
            }
            else if (IsInterruptedResumableState())
            {
                _selectedTuneProfile = _snapshot.State.ProfileName;
                _resumeInterruptedMode = true;
                _deepenMode = false;
            }
            else if (HasExistingMatchingCompletedTune())
            {
                int curRank;
                string nextProf;
                bool canDeepen = CanWizardDeepenExistingTune(out curRank, out nextProf);
                if (canDeepen)
                {
                    _selectedTuneProfile = nextProf;
                    _deepenMode = true;
                    _resumeInterruptedMode = false;
                }
                else if (curRank >= 4)
                {
                    _selectedTuneProfile = "FullWeek";
                    _deepenMode = true;
                    _resumeInterruptedMode = false;
                }
            }
            BindTab1();
        }

        public bool IsStartupButtonEnabled
        {
            get { return _btnToggleStartup != null && _btnToggleStartup.Enabled; }
        }

        public string StartupButtonText
        {
            get { return _btnToggleStartup != null ? _btnToggleStartup.Text : string.Empty; }
        }

        public bool IsStartupSwitchOn
        {
            get { return _btnToggleStartup != null && _btnToggleStartup.Selected; }
        }

        public bool IsResetWindowsButtonEnabled
        {
            get { return _btnResetWindows != null && _btnResetWindows.Enabled; }
        }

        public bool IsApplyCurveEnabled
        {
            get { return _btnApplyCurve != null && _btnApplyCurve.Enabled; }
        }

        public bool IsApplyCurveConfirmedLocked
        {
            get { return _btnApplyCurve != null && _btnApplyCurve.IsConfirmedLocked; }
        }

        public string ApplyCurveButtonText
        {
            get { return _btnApplyCurve != null ? _btnApplyCurve.Text : string.Empty; }
        }

        public string FooterStatusText
        {
            get { return _lblFooterStatus != null ? _lblFooterStatus.Text : string.Empty; }
        }

        public bool IsQuickSaveProfileEnabled
        {
            get { return _btnQuickSaveProfile != null && _btnQuickSaveProfile.Enabled; }
        }

        public bool IsVaultSaveCurrentEnabled
        {
            get { return _btnVaultSaveCurrent != null && _btnVaultSaveCurrent.Enabled; }
        }

        public bool IsAbortedBannerVisible
        {
            get { return _abortedBannerActive; }
        }

        public bool IsUsbImportBannerVisible
        {
            get { return _usbBannerActive; }
        }

        public string UsbBannerText
        {
            get { return _lblUsbBanner != null ? _lblUsbBanner.Text : string.Empty; }
        }

        public void SetDetectedUsbTuneForTest(UsbTuneCandidate candidate)
        {
            _usbBannerTestOverride = (candidate != null);
            _detectedUsbTune = candidate;
            UpdateTransientBannerLayout();
        }

        public string TuneBannerText
        {
            get { return _lblTuneBanner != null ? _lblTuneBanner.Text : string.Empty; }
        }

        public Color TuneBannerForeColor
        {
            get { return _lblTuneBanner != null ? _lblTuneBanner.ForeColor : Color.Empty; }
        }

        public void SelectTuneProfileByKey(string profileKey)
        {
            SelectTuneProfile(profileKey);
        }

        public bool IsSiliconVfCardVisible
        {
            get { return IsExpertMode() && _siliconVfCard != null && !_siliconVfCard.IsDisposed && _siliconVfCard.Width > 0 && _siliconVfCard.Height > 0; }
        }

        public bool UseSmartVfSeed
        {
            get { return _useSmartVfSeed; }
        }

        public double PreviewBclkMhz
        {
            get { return _previewBclkMhz; }
        }

        public string SmartSeedToggleText
        {
            get { return _btnSmartSeedToggle != null ? _btnSmartSeedToggle.Text : string.Empty; }
        }

        public void SetPreviewBclkForTest(double bclkMhz)
        {
            _previewBclkUserAdjusted = true;
            _previewBclkMhz = Math.Round(SiliconPredictor.ClampBclk(bclkMhz), 2, MidpointRounding.AwayFromZero);
            UpdateSiliconVfCardUi();
        }

        public void ToggleSmartVfSeedForTest()
        {
            _useSmartVfSeed = !_useSmartVfSeed;
            UpdateSiliconVfCardUi();
        }

        public void JumpToSweetSpotForTest()
        {
            if (_snapshot != null && _snapshot.SiliconModel != null && _snapshot.SiliconModel.HasHistory)
            {
                _previewBclkUserAdjusted = true;
                _previewBclkMhz = _snapshot.SiliconModel.SweetSpotZeroWeakestBclk;
                UpdateSiliconVfCardUi();
            }
        }

        public bool IsGuidedSetupVisible
        {
            get { return _isGuidedSetupVisible; }
        }

        public bool IsCpuUpgradeWizardActive
        {
            get { return _isGuidedSetupVisible && IsCpuUpgradeWizardMode(); }
        }

        public string HeaderDisplayedCpuSummary
        {
            get { return ComputeHeaderCpuSummary(); }
        }

        public int CurrentWizardStep
        {
            get { return _wizardStep; }
        }

        public bool IsTabBarVisible
        {
            get { return _tabBtn0 != null && !_isGuidedSetupVisible && (!Visible || _tabBtn0.Visible); }
        }

        public bool IsExperienceToggleVisible
        {
            get { return _experienceToggle != null && !_isGuidedSetupVisible && (!Visible || _experienceToggle.Visible); }
        }

        public bool IsBiosSimplePocketLayout
        {
            get { return !IsExpertMode() && _biosBreadcrumbCard != null && _biosBreadcrumbCard.SimpleMode && (!Visible || _am5UnlocksControl == null || !_am5UnlocksControl.Visible); }
        }

        public bool IsBiosShowingSimpleFixes
        {
            get { return _biosBreadcrumbCard != null && _biosBreadcrumbCard.SimpleMode && _biosBreadcrumbCard.IsShowingSimpleFixes; }
        }

        public bool IsWizardNextMutedGated
        {
            get { return _btnWizardStep2Next != null && _btnWizardStep2Next.IsMutedGated; }
        }

        public string SetupGuideButtonText
        {
            get { return _btnSetupGuide != null ? _btnSetupGuide.Text : string.Empty; }
        }

        public bool IsHeroThermalVisible
        {
            get { return _heroThermal != null && IsExpertMode() && (!Visible || _heroThermal.Visible); }
        }

        public int VisibleSpeedCardCount
        {
            get
            {
                if (_speedCards == null) return 0;
                if (!Visible) return _speedCards.Length;
                int cnt = 0;
                for (int i = 0; i < _speedCards.Length; i++)
                {
                    if (_speedCards[i] != null && _speedCards[i].Visible) cnt++;
                }
                return cnt;
            }
        }

        public string WizardPrimaryCtaText
        {
            get
            {
                if (_wizardStep == 1 && _btnWizardStep1Primary != null) return _btnWizardStep1Primary.Text;
                if (_wizardStep == 2 && _btnWizardStep2Next != null) return _btnWizardStep2Next.Text;
                if (_wizardStep == 3 && _btnOnboardingStart != null) return _btnOnboardingStart.Text;
                return string.Empty;
            }
        }

        public string CurrentExperienceMode
        {
            get { return IsExpertMode() ? UiPreferences.ExperienceModeExpert : UiPreferences.ExperienceModeSimple; }
        }

        public bool IsThermalPptUnlockButtonVisible
        {
            get { return _btnPptUnlock != null && _btnPptUnlock.Visible; }
        }

        public string ThermalPptUnlockButtonText
        {
            get { return _btnPptUnlock != null ? _btnPptUnlock.Text : string.Empty; }
        }

        public bool IsVerifyRamImcButtonVisible
        {
            get { return _btnVerifyRamImc != null && _btnVerifyRamImc.Visible; }
        }

        public bool IsWizardExistingTuneMode
        {
            get { return HasExistingMatchingCompletedTune(); }
        }

        public bool IsWizardStartFreshSelected
        {
            get { return _wizardExistingStartFresh; }
        }

        public string OnboardingSelectedProfile
        {
            get { return _onboardingSelectedProfile; }
        }

        public int Am5ActiveActionButtonCount
        {
            get { return _am5UnlocksControl != null ? _am5UnlocksControl.ActiveActionButtonCount : 0; }
        }

        public string Tab3ButtonText
        {
            get { return _tabBtn3 != null ? _tabBtn3.Text : string.Empty; }
        }

        public bool InvokeAm5UnlockActionForTest(string actionKey)
        {
            return _am5UnlocksControl != null && _am5UnlocksControl.InvokeActionForTest(actionKey);
        }

        public void SetWizardStartFreshForTest(bool startFresh)
        {
            if (!HasExistingMatchingCompletedTune()) return;
            int curRank;
            string nextProf;
            bool canDeepen = CanWizardDeepenExistingTune(out curRank, out nextProf);
            if (!startFresh && !canDeepen && curRank < 4)
            {
                return;
            }
            _wizardExistingStartFresh = startFresh;
            _wizardExistingModeOverridden = true;
            if (!startFresh && canDeepen && StateService.GetProfileRank(_onboardingSelectedProfile) <= curRank)
            {
                _onboardingSelectedProfile = nextProf;
            }
            else if (startFresh && _snapshot != null && _snapshot.State != null && StateService.GetProfileRank(_snapshot.State.ProfileName) >= 1)
            {
                _onboardingSelectedProfile = _snapshot.State.ProfileName;
            }
            UpdateOnboardingPresetSelection();
            if (_wizardStep3Panel != null) _wizardStep3Panel.Invalidate();
        }

        public void SwitchTab(int tabIndex)
        {
            SelectTab(tabIndex);
        }

        public void ShowGuidedSetup()
        {
            _wizardExistingModeOverridden = false;
            SetWizardStep(1);
        }

        public void SetWizardStep(int step)
        {
            if (step < 1) step = 1;
            if (step > 3) step = 3;
            _wizardStep = step;
            _isGuidedSetupVisible = true;

            if (_tabBtn0 != null) _tabBtn0.Selected = false;
            if (_tabBtn1 != null) _tabBtn1.Selected = false;
            if (_tabBtnGpu != null) _tabBtnGpu.Selected = false;
            if (_tabBtn2 != null) _tabBtn2.Selected = false;
            if (_tabBtn3 != null) _tabBtn3.Selected = false;
            if (_btnSetupGuide != null) _btnSetupGuide.Selected = true;

            SyncChromeForWizardMode();
            BindOnboardingUi();
            if (_headerPanel != null) _headerPanel.Invalidate();
            MaybeEnsureLanDashboardForTab1();
        }

        private void SyncChromeForWizardMode()
        {
            bool wiz = _isGuidedSetupVisible;
            bool expert = IsExpertMode();

            if (_btnSetupGuide != null) _btnSetupGuide.Visible = !wiz;
            if (_experienceToggle != null) _experienceToggle.Visible = !wiz;
            if (_btnWizardSkip != null) _btnWizardSkip.Visible = wiz;

            if (_tabBtn0 != null) _tabBtn0.Visible = !wiz;
            if (_tabBtn1 != null) _tabBtn1.Visible = !wiz;
            if (_tabBtnGpu != null) _tabBtnGpu.Visible = !wiz;
            if (_tabBtn2 != null) _tabBtn2.Visible = !wiz;
            if (_tabBtn3 != null) _tabBtn3.Visible = !wiz;
            if (_lblNavContext != null) _lblNavContext.Visible = (!wiz && expert);
            if (_btnQuickWeb != null) _btnQuickWeb.Visible = (!wiz && expert);

            if (wiz)
            {
                if (_transientInstallBanner != null) _transientInstallBanner.Visible = false;
                if (_usbImportBanner != null) _usbImportBanner.Visible = false;
                _usbBannerActive = false;
                if (_tab0Panel != null) _tab0Panel.Visible = false;
                if (_tab1Panel != null) _tab1Panel.Visible = false;
                if (_tab2Panel != null) _tab2Panel.Visible = false;
                if (_tab3Panel != null) _tab3Panel.Visible = false;
                if (_tabGpuPanel != null) _tabGpuPanel.Visible = false;

                if (_rootPanel != null && _rootPanel.Height != 720)
                {
                    _rootPanel.Size = new Size(1080, 720);
                    ClientSize = new Size(1080, 720);
                }

                if (_onboardingPanel != null)
                {
                    _onboardingPanel.Location = new Point(0, 64);
                    _onboardingPanel.Size = new Size(1080, 656);
                    _onboardingPanel.Visible = true;
                    _onboardingPanel.BringToFront();
                }

                if (_wizardStep1Panel != null) _wizardStep1Panel.Visible = (_wizardStep == 1);
                if (_wizardStep2Panel != null) _wizardStep2Panel.Visible = (_wizardStep == 2);
                if (_wizardStep3Panel != null) _wizardStep3Panel.Visible = (_wizardStep == 3);
            }
            else
            {
                if (_onboardingPanel != null) _onboardingPanel.Visible = false;
                if (_tab0Panel != null) _tab0Panel.Visible = (_activeTab == 0);
                if (_tab1Panel != null) _tab1Panel.Visible = (_activeTab == 1);
                if (_tab2Panel != null) _tab2Panel.Visible = (_activeTab == 2);
                if (_tab3Panel != null) _tab3Panel.Visible = (_activeTab == 3);
                if (_tabGpuPanel != null) _tabGpuPanel.Visible = (_activeTab == 4);
            }
        }

        public void SetExperienceMode(string mode)
        {
            string normalized = StateService.NormalizeExperienceMode(mode);
            if (_uiPrefs == null) _uiPrefs = new UiPreferences();
            _uiPrefs.ExperienceMode = normalized;
            if (_experienceToggle != null)
            {
                _experienceToggle.IsExpert = IsExpertMode();
            }
            string prefDir = (_snapshot != null && !string.IsNullOrEmpty(_snapshot.StateDir))
                ? _snapshot.StateDir
                : _stateDirOverride;
            if (!string.IsNullOrEmpty(prefDir) && (_snapshot == null || _snapshot.State == null || !_snapshot.State.IsSampleShowcase))
            {
                try
                {
                    _uiPrefs = StateService.SaveUiPreferences(prefDir, _uiPrefs);
                    NotifyUiPreferencesChanged();
                }
                catch
                {
                }
            }
            ApplyExperienceModeToUi();
            BindSnapshotToUi();
        }

        public void ApplyCustomSnapshotForPreview(AppSnapshot snap, UiPreferences prefs)
        {
            if (snap == null) return;
            _snapshot = snap;
            _uiPrefs = prefs != null
                ? new UiPreferences
                {
                    MinimizeToTray = prefs.MinimizeToTray,
                    CloseAction = prefs.CloseAction,
                    ExperienceMode = prefs.ExperienceMode,
                    OnboardingDismissed = prefs.OnboardingDismissed,
                    OnboardingDismissedCpuKey = prefs.OnboardingDismissedCpuKey,
                    IgnoreThermalPptCapOnApply = prefs.IgnoreThermalPptCapOnApply
                }
                : new UiPreferences();
            _sessionSkippedCpuUpgrade = false;
            if (!_snapshot.IsCpuUpgradePending && _snapshot.State != null && _snapshot.State.HasState &&
                _snapshot.CpuMatch != null && !_snapshot.CpuMatch.Matches)
            {
                StateService.DetectCpuUpgradeContext(_snapshot);
            }
            if (_snapshot.AdvisorReport == null)
            {
                _snapshot.AdvisorReport = HardwareAdvisor.BuildReport(_snapshot, _uiPrefs, false);
            }
            _pendingSafetyAddCo = _snapshot.State != null ? _snapshot.State.UserSafetyAddCo : 0;
            _previewStockZero = false;
            _appliedInCurrentSession = false;
            _hasCustomActionStatus = false;
            _previewBclkUserAdjusted = false;
            _previewBclkMhz = ResolveLiveBclkForPreview();
            _pendingCoreAdjust.Clear();
            if (_snapshot.State != null && _snapshot.State.Cores != null)
            {
                for (int i = 0; i < _snapshot.State.Cores.Count; i++)
                {
                    CoreRecord c = _snapshot.State.Cores[i];
                    _pendingCoreAdjust[c.LogicalCore] = c.UserAdjustCo;
                }
            }
            if (IsInterruptedResumableState())
            {
                _selectedTuneProfile = _snapshot.State.ProfileName;
                _resumeInterruptedMode = true;
                _deepenMode = false;
            }
            else if (HasExistingMatchingCompletedTune())
            {
                int curRank;
                string nextProf;
                bool canDeepen = CanWizardDeepenExistingTune(out curRank, out nextProf);
                if (canDeepen)
                {
                    _selectedTuneProfile = nextProf;
                    _deepenMode = true;
                    _resumeInterruptedMode = false;
                }
                else if (curRank >= 4)
                {
                    _selectedTuneProfile = "FullWeek";
                    _deepenMode = true;
                    _resumeInterruptedMode = false;
                }
                else
                {
                    _selectedTuneProfile = string.IsNullOrEmpty(_snapshot.NextRecommendedProfile) ? "Standard" : _snapshot.NextRecommendedProfile;
                    _deepenMode = false;
                    _resumeInterruptedMode = false;
                }
            }
            else
            {
                _selectedTuneProfile = string.IsNullOrEmpty(_snapshot.NextRecommendedProfile) ? "Standard" : _snapshot.NextRecommendedProfile;
                _deepenMode = _snapshot.CanDeepenRecommended && _snapshot.CpuMatch != null && _snapshot.CpuMatch.Matches;
                _resumeInterruptedMode = false;
            }
            if (_experienceToggle != null)
            {
                _experienceToggle.IsExpert = IsExpertMode();
            }
            ApplyExperienceModeToUi();
            BindSnapshotToUi();
        }

        private bool IsExpertMode()
        {
            return _uiPrefs != null &&
                string.Equals(_uiPrefs.ExperienceMode, UiPreferences.ExperienceModeExpert, StringComparison.OrdinalIgnoreCase);
        }

        private bool IsCpuUpgradeWizardMode()
        {
            return _snapshot != null &&
                (_snapshot.IsCpuUpgradePending || StateService.IsCpuMismatchWithSavedState(_snapshot)) &&
                !HasExistingMatchingCompletedTune() &&
                !_snapshot.IsRunActive;
        }

        private string GetPreviousCpuShortName()
        {
            if (_snapshot == null) return string.Empty;
            string raw = _snapshot.PreviousCpuName;
            if (string.IsNullOrEmpty(raw) && StateService.IsCpuMismatchWithSavedState(_snapshot) &&
                _snapshot.State != null && _snapshot.State.Hardware != null)
            {
                raw = _snapshot.State.Hardware.CpuName;
            }
            if (string.IsNullOrEmpty(raw)) return string.Empty;
            return FormatShortCpuName(raw);
        }

        private bool IsOnboardingDismissedForCurrentCpu()
        {
            if (_uiPrefs == null) return false;
            string liveKey = (_snapshot != null && _snapshot.LiveCpu != null)
                ? StateService.ComputeCpuOnboardingKey(_snapshot.LiveCpu)
                : string.Empty;

            if (IsCpuUpgradeWizardMode())
            {
                if (_sessionSkippedCpuUpgrade) return true;
                return _uiPrefs.OnboardingDismissed &&
                    !string.IsNullOrEmpty(_uiPrefs.OnboardingDismissedCpuKey) &&
                    !string.IsNullOrEmpty(liveKey) &&
                    string.Equals(_uiPrefs.OnboardingDismissedCpuKey, liveKey, StringComparison.OrdinalIgnoreCase);
            }

            if (!_uiPrefs.OnboardingDismissed) return false;
            if (string.IsNullOrEmpty(_uiPrefs.OnboardingDismissedCpuKey)) return true;
            return string.IsNullOrEmpty(liveKey) ||
                string.Equals(_uiPrefs.OnboardingDismissedCpuKey, liveKey, StringComparison.OrdinalIgnoreCase);
        }

        private bool ShouldAutoOpenGuidedSetup()
        {
            if (_snapshot == null || _snapshot.State == null) return false;
            if (_snapshot.IsRunActive) return false;
            if (IsCpuUpgradeWizardMode())
            {
                return !IsOnboardingDismissedForCurrentCpu();
            }
            if (_snapshot.State.IsSampleShowcase) return false;
            if (IsOnboardingDismissedForCurrentCpu()) return false;
            if (IsInterruptedResumableState()) return false;
            if (!string.IsNullOrEmpty(_snapshot.State.Status) &&
                _snapshot.State.Status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase))
            {
                return false;
            }
            bool hasCompletedForLiveCpu = _snapshot.State.HasState &&
                string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) &&
                _snapshot.CpuMatch != null &&
                _snapshot.CpuMatch.Matches;
            return !hasCompletedForLiveCpu;
        }

        public MainForm(string repoRoot, string stateDirOverride, bool allowSampleFallback, bool hideOnClose)
        {
            _repoRoot = repoRoot;
            _stateDirOverride = stateDirOverride;
            _allowSampleFallback = allowSampleFallback;
            _hideOnClose = hideOnClose;
            _pendingCoreAdjust = new Dictionary<int, int>();
            _uiPrefs = new UiPreferences();
            _wizardStep = 1;
            _selectedTuneProfile = "Standard";
            _onboardingSelectedProfile = "Standard";
            _wizardExistingStartFresh = false;
            _wizardExistingModeOverridden = false;
            _lastWizardTuneKey = string.Empty;
            _useSmartVfSeed = true;
            _previewBclkMhz = 100.0;
            _previewBclkUserAdjusted = false;
            _statusMessage = string.Empty;
            _statusMessageColor = DarkTheme.TextSecondary;
            _appliedInCurrentSession = false;
            _hasCustomActionStatus = false;
            _tuneBannerOpensBiosGuide = false;
            _vaultStatusMessage = "Local only until you opt in or check Cloud Backup.";
            _vaultStatusColor = DarkTheme.TextSecondary;
            _detectedPortableFolders = new List<PortableFolderCandidate>();
            _fetchedCloudProfiles = new List<CloudVaultProfile>();
            _currentQrPayload = string.Empty;
            _currentOnboardingQrPayload = string.Empty;
            _currentLanQrUrl = null;

            _brandTitleFont = DarkTheme.CreateFont(19f, FontStyle.Bold);
            _brandSubFont = DarkTheme.CreateFont(11.5f, FontStyle.Regular);
            _badgeFont = DarkTheme.CreateFont(11f, FontStyle.Bold);
            _sectionTitleFont = DarkTheme.CreateFont(13.5f, FontStyle.Bold);
            _bodyFont = DarkTheme.CreateFont(12f, FontStyle.Regular);
            _smallFont = DarkTheme.CreateFont(11f, FontStyle.Regular);
            _monoFont = DarkTheme.CreateMonoFont(11.5f, FontStyle.Regular);
            _btnFont = DarkTheme.CreateFont(12f, FontStyle.Bold);
            _wizardTitleFont = DarkTheme.CreateFont(26f, FontStyle.Bold);
            _wizardSubFont = DarkTheme.CreateFont(13.5f, FontStyle.Regular);
            _wizardCtaFont = DarkTheme.CreateFont(14.5f, FontStyle.Bold);
            _simpleHeroPctFont = DarkTheme.CreateFont(34f, FontStyle.Bold);

            Text = StateService.BuildMainWindowTitle(null);
            BackColor = DarkTheme.BgCanvas;
            ForeColor = DarkTheme.TextPrimary;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(1080, 720);
            MinimumSize = new Size(1080, 720);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            MaximizeBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            DoubleBuffered = true;

            _ownedWindowIcon = DarkTheme.CreateBoltIcon(32, DarkTheme.AccentCyan, false);
            Icon = _ownedWindowIcon;
            _headerBoltBmp = DarkTheme.RenderBoltBitmap(34, DarkTheme.AccentCyan, false);

            BuildUi();

            _refreshTimer = new System.Windows.Forms.Timer();
            _refreshTimer.Interval = 2500;
            _refreshTimer.Tick += delegate
            {
                if (Visible && WindowState != FormWindowState.Minimized)
                {
                    RefreshData(false);
                }
            };

            RefreshData(true);
            StartBackgroundPdhBoostProbeIfNeeded();
            if (ShouldAutoOpenGuidedSetup())
            {
                ShowGuidedSetup();
            }
            else
            {
                SelectTab(0);
            }
        }

        private void StartBackgroundPdhBoostProbeIfNeeded()
        {
            if (_pdhBoostProbeStarted || _allowSampleFallback || _snapshot == null) return;
            if (_snapshot.State != null && (_snapshot.State.IsSampleShowcase || _snapshot.State.IsSimulated)) return;
            if (_snapshot.LiveCpu == null || _snapshot.LiveCpu.InitialFmaxMhz > 0) return;
            if (_snapshot.AdvisorReport == null || !_snapshot.AdvisorReport.SupportsFmaxBoostOverride) return;

            _pdhBoostProbeStarted = true;
            CpuIdentity probeCpu = StateService.CloneCpuIdentity(_snapshot.LiveCpu);
            string probeStateDir = _snapshot.StateDir;
            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    int peakMhz;
                    if (StateService.TryProbePositivePboBoostMhz(probeCpu, probeStateDir, out peakMhz) && peakMhz > 0)
                    {
                        if (!IsDisposed && IsHandleCreated)
                        {
                            BeginInvoke((Action)delegate
                            {
                                RefreshData(false);
                            });
                        }
                    }
                }
                catch
                {
                }
            });
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyDarkTitleBarAndRoundedCorners(Handle);
        }

        protected override void OnVisibleChanged(EventArgs e)
        {
            base.OnVisibleChanged(e);
            UpdateTimerActiveState();
            MaybeEnsureLanDashboardForTab1();
        }

        protected override void OnResize(EventArgs e)
        {
            base.OnResize(e);
            if (!_restoringFromTray &&
                Visible &&
                WindowState == FormWindowState.Minimized &&
                !_allowSampleFallback &&
                _hideOnClose)
            {
                ReloadUiPreferences();
                if (_uiPrefs != null && _uiPrefs.MinimizeToTray)
                {
                    HideToSystemTray();
                    return;
                }
            }
            UpdateTimerActiveState();
        }

        public void ReloadUiPreferences()
        {
            string dir = (_snapshot != null && !string.IsNullOrEmpty(_snapshot.StateDir))
                ? _snapshot.StateDir
                : _stateDirOverride;
            _uiPrefs = StateService.LoadUiPreferences(dir);
        }

        public void HideToSystemTray()
        {
            if (_refreshTimer != null) _refreshTimer.Stop();
            Hide();
            NativeMethods.TrimWorkingSet();
        }

        private void NotifyUiPreferencesChanged()
        {
            EventHandler<UiPreferences> handler = UiPreferencesChanged;
            if (handler != null)
            {
                handler(this, _uiPrefs);
            }
        }

        public static string CloseChoiceToAction(CloseDialogChoice choice)
        {
            return CloseUndervoltyDialog.ChoiceToActionString(choice);
        }

        private void UpdateTimerActiveState()
        {
            if (_refreshTimer == null) return;
            bool shouldRun = Visible && WindowState != FormWindowState.Minimized && !_allowSampleFallback;
            if (shouldRun && !_refreshTimer.Enabled)
            {
                _refreshTimer.Start();
            }
            else if (!shouldRun && _refreshTimer.Enabled)
            {
                _refreshTimer.Stop();
            }
        }

        public bool IsRefreshTimerRunning()
        {
            return _refreshTimer != null && _refreshTimer.Enabled;
        }

        public void ForceExit()
        {
            _isExitRequested = true;
            if (_refreshTimer != null) _refreshTimer.Stop();
            Close();
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (_hideOnClose && !_isExitRequested && e.CloseReason == CloseReason.UserClosing)
            {
                ReloadUiPreferences();
                string action = StateService.NormalizeCloseAction(_uiPrefs != null ? _uiPrefs.CloseAction : UiPreferences.CloseActionMinimizeToTray);

                if (string.Equals(action, UiPreferences.CloseActionMinimizeToTray, StringComparison.OrdinalIgnoreCase))
                {
                    e.Cancel = true;
                    HideToSystemTray();
                    return;
                }

                if (!_allowSampleFallback)
                {
                    RefreshData(false);
                }

                if (_snapshot != null && _snapshot.IsRunActive)
                {
                    DialogResult activeChoice = MessageBox.Show(
                        this,
                        "A Curve Optimizer tuning run is currently active.\n\n" +
                        "• Click YES to STOP & PAUSE the run (resets CO = 0 and disables auto-resume) before exiting.\n" +
                        "• Click NO to minimize Undervolty to the System Tray while the tuning run continues.\n" +
                        "• Click CANCEL to stay open.",
                        "Undervolty — Tuning Run Active",
                        MessageBoxButtons.YesNoCancel,
                        MessageBoxIcon.Question);
                    if (activeChoice == DialogResult.Cancel)
                    {
                        e.Cancel = true;
                        return;
                    }
                    if (activeChoice == DialogResult.No)
                    {
                        e.Cancel = true;
                        HideToSystemTray();
                        return;
                    }
                    try
                    {
                        StateService.RequestGracefulStop(_snapshot.StateDir);
                        Thread.Sleep(250);
                    }
                    catch
                    {
                    }
                    _isExitRequested = true;
                    if (_refreshTimer != null) _refreshTimer.Stop();
                    base.OnFormClosing(e);
                    return;
                }

                if (string.Equals(action, UiPreferences.CloseActionAsk, StringComparison.OrdinalIgnoreCase))
                {
                    bool hasCompletedTune = _snapshot != null && _snapshot.State != null && _snapshot.State.HasState &&
                        string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
                    bool hasBootAutoApply = _snapshot != null && _snapshot.StartupAutoApplyEffective;
                    if (!hasCompletedTune && !hasBootAutoApply)
                    {
                        _isExitRequested = true;
                        if (_refreshTimer != null) _refreshTimer.Stop();
                        base.OnFormClosing(e);
                        return;
                    }

                    using (CloseUndervoltyDialog dlg = new CloseUndervoltyDialog(_snapshot, false))
                    {
                        dlg.ShowDialog(this);
                        if (dlg.Choice == CloseDialogChoice.Cancel)
                        {
                            e.Cancel = true;
                            return;
                        }
                        string chosenAction = CloseChoiceToAction(dlg.Choice);
                        if (dlg.RememberChoice && _snapshot != null && !string.IsNullOrEmpty(_snapshot.StateDir))
                        {
                            if (_uiPrefs == null) _uiPrefs = new UiPreferences();
                            _uiPrefs.CloseAction = chosenAction;
                            try
                            {
                                _uiPrefs = StateService.SaveUiPreferences(_snapshot.StateDir, _uiPrefs);
                                NotifyUiPreferencesChanged();
                            }
                            catch
                            {
                            }
                        }
                        action = chosenAction;
                    }
                }

                if (string.Equals(action, UiPreferences.CloseActionMinimizeToTray, StringComparison.OrdinalIgnoreCase))
                {
                    e.Cancel = true;
                    HideToSystemTray();
                    return;
                }

                if (string.Equals(action, UiPreferences.CloseActionExitResetCo, StringComparison.OrdinalIgnoreCase))
                {
                    SetStatusMessage("Resetting live CPU to Stock CO = 0 via UAC before exiting...", DarkTheme.AccentAmber);
                    Update();
                    string err;
                    bool resetOk = StateService.LaunchStockResetForExit(_repoRoot, _snapshot, out err);
                    if (!resetOk)
                    {
                        e.Cancel = true;
                        bool wasCancelled = StateService.IsUserCancelledError(err);
                        SetStatusMessage(
                            wasCancelled
                                ? "Reset to Stock CO = 0 was cancelled — Undervolty stayed open."
                                : ("Reset to Stock CO = 0 failed: " + (string.IsNullOrEmpty(err) ? "Unknown error." : err)),
                            wasCancelled ? DarkTheme.AccentAmber : DarkTheme.AccentRed);
                        return;
                    }
                }

                _isExitRequested = true;
                if (_refreshTimer != null) _refreshTimer.Stop();
            }
            base.OnFormClosing(e);
        }

        public void BringToFrontAndFocus()
        {
            _restoringFromTray = true;
            try
            {
                if (WindowState == FormWindowState.Minimized)
                {
                    WindowState = FormWindowState.Normal;
                }
                if (!Visible)
                {
                    Show();
                }
                if (WindowState == FormWindowState.Minimized)
                {
                    WindowState = FormWindowState.Normal;
                }
                if (NativeMethods.IsIconic(Handle))
                {
                    NativeMethods.ShowWindow(Handle, NativeMethods.SW_RESTORE);
                }
                Activate();
                NativeMethods.SetForegroundWindow(Handle);
            }
            finally
            {
                _restoringFromTray = false;
            }
            RefreshData(false);
            UpdateTimerActiveState();
            MaybeEnsureLanDashboardForTab1();
        }

        public void SelectTab(int tabIndex)
        {
            if (tabIndex < 0) tabIndex = 0;
            if (tabIndex > 4) tabIndex = 4;
            _activeTab = tabIndex;
            _isGuidedSetupVisible = false;

            if (_btnSetupGuide != null) _btnSetupGuide.Selected = false;

            _tabBtn0.Selected = (_activeTab == 0);
            _tabBtn1.Selected = (_activeTab == 1);
            if (_tabBtnGpu != null) _tabBtnGpu.Selected = (_activeTab == 4);
            _tabBtn2.Selected = (_activeTab == 2);
            _tabBtn3.Selected = (_activeTab == 3);
            UpdateTab3NavButtonAttention();

            SyncChromeForWizardMode();
            UpdateTransientBannerLayout();
            if (_activeTab == 4 && _tabGpuPanel != null)
            {
                _tabGpuPanel.RefreshFromDiskAndHardwareAsync(!_allowSampleFallback);
            }
            if (_headerPanel != null) _headerPanel.Invalidate();
            MaybeEnsureLanDashboardForTab1();
        }

        private void MaybeEnsureLanDashboardForTab1()
        {
            bool needsLanQrServer = (_isGuidedSetupVisible && _wizardStep == 2) ||
                (!_isGuidedSetupVisible && (_activeTab == 1 || _activeTab == 3));
            if (needsLanQrServer && Visible && Opacity > 0.5 &&
                string.IsNullOrEmpty(_stateDirOverride) &&
                (_snapshot == null || _snapshot.State == null || !_snapshot.State.IsSampleShowcase))
            {
                StateService.EnsureWebDashboardRunningAsync(_repoRoot, 8484);
            }
        }

        public void ApplyProfileVaultShowcaseForScreenshot()
        {
            if (_snapshot == null)
            {
                _snapshot = StateService.LoadSnapshot(_repoRoot, _stateDirOverride, true);
            }
            StateService.ApplyProfileVaultShowcase(_snapshot);
            _fetchedCloudProfiles = new List<CloudVaultProfile>(_snapshot.CloudProfiles);
            _hasQueriedCloud = true;
            _vaultStatusMessage = "3 cloud backups verified (Board + CPU)";
            _vaultStatusColor = DarkTheme.AccentGreen;
            _pendingSafetyAddCo = _snapshot.State.UserSafetyAddCo;
            _previewStockZero = false;
            _previewBclkUserAdjusted = false;
            _previewBclkMhz = (_snapshot.SiliconModel != null && _snapshot.SiliconModel.LiveBclkMhz >= 95.0)
                ? _snapshot.SiliconModel.LiveBclkMhz
                : 100.0;
            _pendingCoreAdjust.Clear();
            BindSnapshotToUi();
            SelectTab(2);
        }

        public void ShowCrashDialogIfNeeded(bool forceManual)
        {
            if (_snapshot == null) return;
            bool shouldShow = forceManual
                ? StateService.IsCrashHoldActive(_snapshot)
                : StateService.ShouldAutoShowCrashDialog(_snapshot);
            if (!shouldShow) return;
            if (!forceManual && !Visible) return;

            PostCrashAlert alert = _snapshot.CrashAlert.Exists ? _snapshot.CrashAlert : new PostCrashAlert
            {
                Active = true,
                CpuName = _snapshot.State.Hardware.CpuName,
                PreviousSafetyAddCo = _snapshot.State.UserSafetyAddCo,
                RecommendedSafetyAddCo = Math.Min(15, _snapshot.State.UserSafetyAddCo + 2),
                Reason = string.IsNullOrEmpty(_snapshot.BootGuard.Reason)
                    ? "Anti-bootloop startup guard tripped during previous boot."
                    : _snapshot.BootGuard.Reason
            };

            using (CrashRecoveryDialog dlg = new CrashRecoveryDialog(alert))
            {
                dlg.ShowDialog(Visible ? (IWin32Window)this : null);
                HandleCrashRecoveryAction(alert, dlg.SelectedAction);
            }
        }

        public void HandleCrashRecoveryAction(PostCrashAlert alert, CrashRecoveryAction action)
        {
            if (action == CrashRecoveryAction.None) return;

            if (action == CrashRecoveryAction.StayAtStock)
            {
                RunElevatedActionAsync(
                    "-PauseAtStockNow",
                    "Holding at stock CO=0 and dismissing crash alert...",
                    null,
                    delegate { SetStatusMessage("Held safely at stock CO = 0 and dismissed crash alert.", DarkTheme.AccentAmber); });
                return;
            }

            if (action == CrashRecoveryAction.ReApplyPreviousUnrelated)
            {
                string args = string.Format(
                    CultureInfo.InvariantCulture,
                    "-SetSafetyMargin {0} -ReArmBoot",
                    StateService.ClampSafetyMargin(alert.PreviousSafetyAddCo));
                RunElevatedActionAsync(
                    args,
                    "Re-applying previous Curve Optimizer profile...",
                    null,
                    delegate
                    {
                        bool startupOn = _snapshot != null && _snapshot.StartupAutoApplyEffective;
                        SetStatusMessage(
                            startupOn
                                ? "Applied to live Ryzen SMU & re-armed Startup Guard."
                                : "Applied to live Ryzen SMU (until reboot).",
                            DarkTheme.AccentGreen);
                    });
                return;
            }

            if (action == CrashRecoveryAction.RaiseAllPlus2AndReApply)
            {
                int nextMargin = StateService.ClampSafetyMargin(Math.Max(alert.RecommendedSafetyAddCo, alert.PreviousSafetyAddCo + 2));
                string args = string.Format(CultureInfo.InvariantCulture, "-SetSafetyMargin {0} -ReArmBoot", nextMargin);
                RunElevatedActionAsync(
                    args,
                    string.Format(CultureInfo.InvariantCulture, "Applying +{0} safety margin & re-arming boot guard...", nextMargin),
                    null,
                    delegate
                    {
                        bool startupOn = _snapshot != null && _snapshot.StartupAutoApplyEffective;
                        SetStatusMessage(
                            startupOn
                                ? "Applied to live Ryzen SMU & re-armed Startup Guard."
                                : "Applied to live Ryzen SMU (until reboot).",
                            DarkTheme.AccentGreen);
                    });
                return;
            }

            if (action == CrashRecoveryAction.RaiseAttributedCorePlus2AndReApply && alert.AttributedCore >= 0)
            {
                int currentAdj = 0;
                if (_snapshot != null && _snapshot.State != null)
                {
                    for (int i = 0; i < _snapshot.State.Cores.Count; i++)
                    {
                        if (_snapshot.State.Cores[i].LogicalCore == alert.AttributedCore)
                        {
                            currentAdj = _snapshot.State.Cores[i].UserAdjustCo;
                            break;
                        }
                    }
                }
                int newCoreAdj = StateService.ClampCoreAdjust(currentAdj + 2);
                string args = string.Format(
                    CultureInfo.InvariantCulture,
                    "-SetSafetyMargin {0} -CoreAdjustMap \"{1}:{2}\" -ReArmBoot",
                    StateService.ClampSafetyMargin(alert.PreviousSafetyAddCo),
                    alert.AttributedCore,
                    newCoreAdj);
                RunElevatedActionAsync(
                    args,
                    string.Format(CultureInfo.InvariantCulture, "Raising Core {0} by +2 and re-applying...", alert.AttributedCore),
                    null,
                    delegate
                    {
                        bool startupOn = _snapshot != null && _snapshot.StartupAutoApplyEffective;
                        SetStatusMessage(
                            startupOn
                                ? "Applied to live Ryzen SMU & re-armed Startup Guard."
                                : "Applied to live Ryzen SMU (until reboot).",
                            DarkTheme.AccentGreen);
                    });
            }
        }

        public void ApplySafetyMarginFromTray(int margin)
        {
            int clamped = StateService.ClampSafetyMargin(margin);
            string args = string.Format(CultureInfo.InvariantCulture, "-SetSafetyMargin {0} -ReArmBoot", clamped);
            RunElevatedActionAsync(
                args,
                string.Format(CultureInfo.InvariantCulture, "Applying +{0} CO safety margin...", clamped),
                null,
                delegate
                {
                    bool startupOn = _snapshot != null && _snapshot.StartupAutoApplyEffective;
                    SetStatusMessage(
                        startupOn
                            ? "Applied to live Ryzen SMU & updated Startup Auto-Apply."
                            : "Applied to live Ryzen SMU (until reboot). Startup Auto-Apply is Off.",
                        DarkTheme.AccentGreen);
                });
        }

        public void PauseAtStockFromTray()
        {
            RunElevatedActionAsync(
                "-PauseAtStockNow",
                "Pausing live CPU undervolt at stock CO = 0 (UAC)...",
                null,
                delegate
                {
                    _appliedInCurrentSession = false;
                    SetStatusMessage("Paused live CPU undervolt at stock CO = 0 (profile kept).", DarkTheme.AccentAmber);
                });
        }

        public void RefreshGpuTabFromTray()
        {
            if (_tabGpuPanel != null && !IsDisposed)
            {
                _tabGpuPanel.RefreshFromDiskAndHardwareAsync(!_allowSampleFallback);
            }
        }

        public void OpenGpuSmartRulesFromTray()
        {
            SelectTab(4);
            if (_tabGpuPanel != null && !IsDisposed)
            {
                _tabGpuPanel.RefreshFromDiskAndHardwareAsync(false);
                _tabGpuPanel.OpenSmartSwitcherRulesDialog();
            }
        }

        public void ToggleStartupAutoApply()
        {
            if (_snapshot == null) return;
            if (_snapshot.StartupAutoApplyEffective)
            {
                RunElevatedActionAsync(
                    "-Uninstall -RemoveTrayStartup",
                    "Disabling Apply on Startup & resetting CPU to CO = 0 (UAC)...",
                    delegate { StateService.UnregisterUserTrayStartup(); },
                    delegate
                    {
                        _appliedInCurrentSession = false;
                        SetStatusMessage("Apply on Startup disabled (live CPU reset to CO = 0).", DarkTheme.AccentAmber);
                        if (_btnToggleStartup != null)
                        {
                            _btnToggleStartup.ShowTransientFeedback("✓ Disabled", DarkTheme.AccentAmber, 2200);
                        }
                    });
            }
            else
            {
                string exePath = StateService.ResolveExePath(_repoRoot);
                string sid = StateService.GetCurrentUserSid();
                string sidArg = string.IsNullOrEmpty(sid) ? string.Empty : string.Format(" -OwnerUserSid \"{0}\"", sid);
                string args = "-Install" + sidArg + " -RegisterTrayStartup -ApplyImmediately";
                RunElevatedActionAsync(
                    args,
                    "Enabling Apply on Startup & applying undervolt now (UAC)...",
                    delegate { StateService.RegisterUserTrayStartup(_repoRoot, exePath); },
                    delegate
                    {
                        _appliedInCurrentSession = true;
                        SetStatusMessage("Apply on Startup enabled & undervolt applied to live CPU.", DarkTheme.AccentGreen);
                        if (_btnToggleStartup != null)
                        {
                            _btnToggleStartup.ShowTransientFeedback("✓ Enabled!", DarkTheme.AccentGreen, 2200);
                        }
                    });
            }
        }

        public void PromptAndResetWindowsDefaults()
        {
            if (_snapshot != null && _snapshot.State != null && _snapshot.State.IsSampleShowcase)
            {
                SetStatusMessage("Sample preview active — launch Undervolty normally to reset Windows defaults.", DarkTheme.AccentAmber);
                return;
            }

            DialogResult confirm = MessageBox.Show(
                this,
                "Revert all Undervolty Windows & startup changes back to stock defaults?\n\n" +
                "This will:\n" +
                "  • Stop any active tuning run and reset live CPU Curve Optimizer to CO = 0\n" +
                "  • Remove Undervolty from Windows Startup (Tray & Boot Auto-Apply)\n" +
                "  • Remove crash-recovery tasks (Undervolty-Resume & Undervolty-UI) and legacy AutoLogon\n" +
                "  • Restore original Windows power, sleep, and Windows Update settings\n\n" +
                "(Your saved profiles and tuning reports are kept safely unless you uninstall Undervolty.)",
                "Undervolty — Reset Windows & Remove Startup",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Warning);
            if (confirm != DialogResult.Yes)
            {
                return;
            }

            string stateDir = _snapshot != null ? _snapshot.StateDir : string.Empty;
            SetStatusMessage("Resetting Windows defaults & removing startup tasks (UAC)...", DarkTheme.AccentAmber);
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool ok = StateService.LaunchElevatedResetWindowsDefaults(_repoRoot, stateDir, out err);
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (ok)
                            {
                                _appliedInCurrentSession = false;
                                RefreshData(true);
                                SetStatusMessage("Restored stock defaults: CPU at CO=0, all startup & auto-resume tasks removed.", DarkTheme.AccentGreen);
                            }
                            else
                            {
                                SetStatusMessage(string.IsNullOrEmpty(err) ? "Reset did not complete." : err, DarkTheme.AccentAmber);
                                RefreshData(false);
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void BuildUi()
        {
            _rootPanel = new DoubleBufferedPanel();
            _rootPanel.Location = new Point(0, 0);
            _rootPanel.Size = new Size(1080, 720);
            _rootPanel.BackColor = DarkTheme.BgCanvas;
            Controls.Add(_rootPanel);

            // 1. Top Header Bar (0..64)
            _headerPanel = new DoubleBufferedPanel();
            _headerPanel.Location = new Point(0, 0);
            _headerPanel.Size = new Size(1080, 64);
            _headerPanel.BackColor = Color.FromArgb(14, 20, 32);
            _headerPanel.Paint += PaintHeaderPanel;
            _rootPanel.Controls.Add(_headerPanel);

            _btnSetupGuide = new SetupGuidePillButton();
            _btnSetupGuide.Location = new Point(374, 17);
            _btnSetupGuide.Size = new Size(122, 30);
            _btnSetupGuide.Click += delegate
            {
                if (_isGuidedSetupVisible)
                {
                    SelectTab(_activeTab);
                }
                else
                {
                    HardwareAdvisorReport advClick = (_snapshot != null) ? _snapshot.AdvisorReport : null;
                    if (advClick != null && advClick.NeedsAnyBiosChange)
                    {
                        SetWizardStep(2);
                    }
                    else
                    {
                        ShowGuidedSetup();
                    }
                }
            };
            _headerPanel.Controls.Add(_btnSetupGuide);

            _experienceToggle = new ExperienceModeToggle();
            _experienceToggle.Location = new Point(512, 17);
            _experienceToggle.Size = new Size(134, 30);
            _experienceToggle.ModeChanged += delegate
            {
                SetExperienceMode(_experienceToggle.IsExpert ? UiPreferences.ExperienceModeExpert : UiPreferences.ExperienceModeSimple);
            };
            _headerPanel.Controls.Add(_experienceToggle);

            _btnWizardSkip = new PillButton();
            _btnWizardSkip.Text = "Skip Setup →";
            _btnWizardSkip.Font = _smallFont;
            _btnWizardSkip.AccentColor = DarkTheme.TextMuted;
            _btnWizardSkip.CornerRadius = 8;
            _btnWizardSkip.Location = new Point(936, 17);
            _btnWizardSkip.Size = new Size(124, 30);
            _btnWizardSkip.Visible = false;
            _btnWizardSkip.Click += delegate
            {
                HardwareAdvisorReport rep = (_snapshot != null) ? _snapshot.AdvisorReport : null;
                bool needsBios = rep != null && rep.NeedsAnyBiosChange;
                bool isCpuUpgrade = IsCpuUpgradeWizardMode();
                if (isCpuUpgrade)
                {
                    string prevCpuShort = GetPreviousCpuShortName();
                    string liveCpuShort = (_snapshot != null && _snapshot.LiveCpu != null)
                        ? FormatShortCpuName(_snapshot.LiveCpu.CpuName)
                        : string.Empty;
                    using (BiosSkipWarningDialog dlg = new BiosSkipWarningDialog(rep, false, true, prevCpuShort, liveCpuShort))
                    {
                        dlg.ShowDialog(this);
                        if (!dlg.SkipConfirmed)
                        {
                            SetWizardStep(needsBios ? 2 : 3);
                            return;
                        }
                    }
                    _sessionSkippedCpuUpgrade = true;
                    SelectTab(0);
                    return;
                }
                if (needsBios)
                {
                    using (BiosSkipWarningDialog dlg = new BiosSkipWarningDialog(rep, false))
                    {
                        dlg.ShowDialog(this);
                        if (!dlg.SkipConfirmed)
                        {
                            if (_wizardStep == 1)
                            {
                                SetWizardStep(2);
                            }
                            return;
                        }
                    }
                }
                DismissOnboardingPreference();
                SelectTab(0);
            };
            _headerPanel.Controls.Add(_btnWizardSkip);

            // 2. Segmented Tab Bar (74..112) — 5 crisp human tabs (My Curve | Tune | GPU | Profiles | BIOS & Unlocks) + context + Web Charts
            _tabBtn0 = CreateNavTab("My Curve", 20, 74, 100, 0);
            _tabBtn1 = CreateNavTab("Tune", 128, 74, 74, 1);
            _tabBtnGpu = CreateNavTab("GPU", 210, 74, 72, 4);
            _tabBtn2 = CreateNavTab("Profiles", 290, 74, 90, 2);
            _tabBtn3 = CreateNavTab("BIOS & Unlocks", 388, 74, 146, 3);
            _rootPanel.Controls.Add(_tabBtn0);
            _rootPanel.Controls.Add(_tabBtn1);
            _rootPanel.Controls.Add(_tabBtnGpu);
            _rootPanel.Controls.Add(_tabBtn2);
            _rootPanel.Controls.Add(_tabBtn3);

            _lblNavContext = new Label();
            _lblNavContext.UseMnemonic = false;
            _lblNavContext.AutoEllipsis = true;
            _lblNavContext.Font = _smallFont;
            _lblNavContext.ForeColor = DarkTheme.TextSecondary;
            _lblNavContext.TextAlign = ContentAlignment.MiddleRight;
            _lblNavContext.Location = new Point(558, 78);
            _lblNavContext.Size = new Size(358, 30);
            _rootPanel.Controls.Add(_lblNavContext);

            _btnQuickWeb = new PillButton();
            _btnQuickWeb.Text = "Web Charts & LAN";
            _btnQuickWeb.Font = _smallFont;
            _btnQuickWeb.AccentColor = DarkTheme.AccentCyan;
            _btnQuickWeb.Location = new Point(924, 76);
            _btnQuickWeb.Size = new Size(136, 34);
            _btnQuickWeb.Click += delegate
            {
                _btnQuickWeb.ShowTransientFeedback("✓ Opening...", DarkTheme.AccentCyan, 1200);
                StateService.OpenWebChartsInBrowser(_repoRoot, 8484);
            };
            _rootPanel.Controls.Add(_btnQuickWeb);

            // 2b. Optional "Running from Downloads/Temp" 1-Click Install Banner (hidden unless running from transient folder)
            _transientInstallBanner = new DoubleBufferedPanel();
            _transientInstallBanner.Location = new Point(20, 120);
            _transientInstallBanner.Size = new Size(1040, 42);
            _transientInstallBanner.Visible = false;
            _transientInstallBanner.Paint += delegate(object s, PaintEventArgs pe)
            {
                Graphics g = pe.Graphics;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                Rectangle r = new Rectangle(0, 0, _transientInstallBanner.Width - 1, _transientInstallBanner.Height - 1);
                using (SolidBrush bg = new SolidBrush(Color.FromArgb(16, 36, 56)))
                using (Pen bd = new Pen(Color.FromArgb(150, DarkTheme.AccentCyan), 1))
                {
                    DarkTheme.FillRoundedRect(g, bg, r, 8);
                    DarkTheme.DrawRoundedRect(g, bd, r, 8);
                }
            };
            _rootPanel.Controls.Add(_transientInstallBanner);

            _lblTransientBanner = new Label();
            _lblTransientBanner.UseMnemonic = false;
            _lblTransientBanner.Text = "Running from Downloads/Temp — use the Windows MSI installer so cleaning Downloads never deletes your saved CO profile.";
            _lblTransientBanner.Font = _smallFont;
            _lblTransientBanner.ForeColor = DarkTheme.TextPrimary;
            _lblTransientBanner.BackColor = Color.Transparent;
            _lblTransientBanner.TextAlign = ContentAlignment.MiddleLeft;
            _lblTransientBanner.Location = new Point(14, 6);
            _lblTransientBanner.Size = new Size(816, 30);
            _transientInstallBanner.Controls.Add(_lblTransientBanner);

            _btnInstallToPc = new PillButton();
            _btnInstallToPc.Text = "Download MSI Installer";
            _btnInstallToPc.Font = _smallFont;
            _btnInstallToPc.IsPrimary = true;
            _btnInstallToPc.AccentColor = DarkTheme.AccentCyan;
            _btnInstallToPc.Location = new Point(838, 6);
            _btnInstallToPc.Size = new Size(188, 30);
            _btnInstallToPc.Click += OnInstallToPcClicked;
            _transientInstallBanner.Controls.Add(_btnInstallToPc);

            // 2c. Optional "New Undervolty USB Tune Found" 1-Click Auto-Import Banner
            _usbImportBanner = new DoubleBufferedPanel();
            _usbImportBanner.Location = new Point(20, 120);
            _usbImportBanner.Size = new Size(1040, 42);
            _usbImportBanner.Visible = false;
            _usbImportBanner.Paint += delegate(object s, PaintEventArgs pe)
            {
                Graphics g = pe.Graphics;
                g.SmoothingMode = SmoothingMode.AntiAlias;
                Rectangle r = new Rectangle(0, 0, _usbImportBanner.Width - 1, _usbImportBanner.Height - 1);
                using (SolidBrush bg = new SolidBrush(Color.FromArgb(14, 38, 28)))
                using (Pen bd = new Pen(Color.FromArgb(165, DarkTheme.AccentGreen), 1))
                {
                    DarkTheme.FillRoundedRect(g, bg, r, 8);
                    DarkTheme.DrawRoundedRect(g, bd, r, 8);
                }
            };
            _rootPanel.Controls.Add(_usbImportBanner);

            _lblUsbBanner = new Label();
            _lblUsbBanner.UseMnemonic = false;
            _lblUsbBanner.Text = "New Undervolty USB Tune Found";
            _lblUsbBanner.Font = _smallFont;
            _lblUsbBanner.ForeColor = DarkTheme.TextPrimary;
            _lblUsbBanner.BackColor = Color.Transparent;
            _lblUsbBanner.TextAlign = ContentAlignment.MiddleLeft;
            _lblUsbBanner.Location = new Point(14, 6);
            _lblUsbBanner.Size = new Size(734, 30);
            _usbImportBanner.Controls.Add(_lblUsbBanner);

            _btnUsbImportApply = new PillButton();
            _btnUsbImportApply.Text = "Import & Apply Now";
            _btnUsbImportApply.Font = _smallFont;
            _btnUsbImportApply.IsPrimary = true;
            _btnUsbImportApply.AccentColor = DarkTheme.AccentGreen;
            _btnUsbImportApply.Location = new Point(756, 6);
            _btnUsbImportApply.Size = new Size(184, 30);
            _btnUsbImportApply.Click += OnUsbImportApplyClicked;
            _usbImportBanner.Controls.Add(_btnUsbImportApply);

            _btnUsbDismiss = new PillButton();
            _btnUsbDismiss.Text = "Later";
            _btnUsbDismiss.Font = _smallFont;
            _btnUsbDismiss.IsPrimary = false;
            _btnUsbDismiss.AccentColor = DarkTheme.TextSecondary;
            _btnUsbDismiss.Location = new Point(948, 6);
            _btnUsbDismiss.Size = new Size(78, 30);
            _btnUsbDismiss.Click += OnUsbDismissClicked;
            _usbImportBanner.Controls.Add(_btnUsbDismiss);

            // 3. Guided 3-Step First-Run Wizard & Tab Content Containers
            _onboardingPanel = new DoubleBufferedPanel();
            _onboardingPanel.Location = new Point(0, 64);
            _onboardingPanel.Size = new Size(1080, 656);
            _onboardingPanel.Visible = false;
            _rootPanel.Controls.Add(_onboardingPanel);

            _tab0Panel = new DoubleBufferedPanel();
            _tab0Panel.Location = new Point(20, 122);
            _tab0Panel.Size = new Size(1040, 582);
            _rootPanel.Controls.Add(_tab0Panel);

            _tab1Panel = new DoubleBufferedPanel();
            _tab1Panel.Location = new Point(20, 122);
            _tab1Panel.Size = new Size(1040, 582);
            _tab1Panel.Visible = false;
            _rootPanel.Controls.Add(_tab1Panel);

            _tab2Panel = new DoubleBufferedPanel();
            _tab2Panel.Location = new Point(20, 122);
            _tab2Panel.Size = new Size(1040, 582);
            _tab2Panel.Visible = false;
            _rootPanel.Controls.Add(_tab2Panel);

            _tab3Panel = new DoubleBufferedPanel();
            _tab3Panel.Location = new Point(20, 122);
            _tab3Panel.Size = new Size(1040, 582);
            _tab3Panel.Visible = false;
            _tab3Panel.Paint += PaintTab3Panel;
            _rootPanel.Controls.Add(_tab3Panel);

            _tabGpuPanel = new GpuTabControl(_repoRoot, _stateDirOverride, _allowSampleFallback);
            _tabGpuPanel.Location = new Point(20, 122);
            _tabGpuPanel.Size = new Size(1040, 582);
            _tabGpuPanel.Visible = false;
            _rootPanel.Controls.Add(_tabGpuPanel);

            BuildOnboardingPanel();
            BuildTab0();
            BuildTab1();
            BuildTab2ProfilesAndCloud();
            BuildTab3BiosAndHistory();
        }

        private PillButton CreateNavTab(string text, int x, int y, int w, int tabIndex)
        {
            PillButton btn = new PillButton();
            btn.Text = text;
            btn.Font = _btnFont;
            btn.AccentColor = DarkTheme.AccentCyan;
            btn.CornerRadius = 8;
            btn.Location = new Point(x, y);
            btn.Size = new Size(w, 36);
            btn.Click += delegate { SelectTab(tabIndex); };
            return btn;
        }

        private void PaintHeaderPanel(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            if (_headerBoltBmp != null)
            {
                g.DrawImage(_headerBoltBmp, 20, 15, 34, 34);
            }

            // Bottom subtle divider
            using (Pen div = new Pen(DarkTheme.Border, 1))
            {
                g.DrawLine(div, 0, _headerPanel.Height - 1, _headerPanel.Width, _headerPanel.Height - 1);
            }

            if (_isGuidedSetupVisible)
            {
                // Minimal calm Wizard top bar: Undervolty logo left, optional NEW CPU badge, clean 3-dot step indicator center, Skip Setup right
                TextRenderer.DrawText(
                    g,
                    "Undervolty",
                    _brandTitleFont,
                    new Rectangle(64, 18, 128, 28),
                    DarkTheme.TextPrimary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                if (IsCpuUpgradeWizardMode())
                {
                    string newCpuTag = "NEW CPU DETECTED";
                    Size nSz = TextRenderer.MeasureText(g, newCpuTag, _badgeFont, new Size(168, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                    int nw = Math.Min(164, Math.Max(124, nSz.Width + 18));
                    Rectangle newCpuRect = new Rectangle(194, 21, nw, 22);
                    using (SolidBrush nb = new SolidBrush(Color.FromArgb(36, DarkTheme.AccentAmber)))
                    using (Pen np = new Pen(Color.FromArgb(165, DarkTheme.AccentAmber), 1.0f))
                    {
                        DarkTheme.FillRoundedRect(g, nb, newCpuRect, 11);
                        DarkTheme.DrawRoundedRect(g, np, newCpuRect, 11);
                    }
                    DarkTheme.DrawCenteredPillText(g, newCpuTag, _badgeFont, newCpuRect, DarkTheme.AccentAmber, TextFormatFlags.EndEllipsis);
                }

                string stepTxt = string.Format(CultureInfo.InvariantCulture, "Step {0} of 3", _wizardStep);
                Size txtSz = TextRenderer.MeasureText(g, stepTxt, _badgeFont, new Size(120, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int dotsW = 54; // 22px active pill + two 8px dots + two 8px gaps
                int totalW = dotsW + 14 + txtSz.Width;
                int sx = (_headerPanel.Width - totalW) / 2;
                int dotY = 28;

                int dx = sx;
                for (int s = 1; s <= 3; s++)
                {
                    bool isCurrent = (s == _wizardStep);
                    bool isDone = (s < _wizardStep);
                    int w = isCurrent ? 22 : 8;
                    Color dotCol = isCurrent ? DarkTheme.AccentCyan : (isDone ? DarkTheme.AccentGreen : DarkTheme.BorderBright);
                    Rectangle dRect = new Rectangle(dx, dotY, w, 8);
                    using (SolidBrush db = new SolidBrush(dotCol))
                    {
                        DarkTheme.FillRoundedRect(g, db, dRect, 4);
                    }
                    dx += w + 8;
                }

                TextRenderer.DrawText(
                    g,
                    stepTxt,
                    _badgeFont,
                    new Rectangle(sx + dotsW + 14, 21, txtSz.Width + 6, 22),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                return;
            }

            string brandTitle = "Undervolty";
            Size brandSize = TextRenderer.MeasureText(g, brandTitle, _brandTitleFont, new Size(200, 26), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            TextRenderer.DrawText(g, brandTitle, _brandTitleFont, new Rectangle(64, 11, brandSize.Width + 6, 26), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            string verBadgeText = StateService.GetAppHeaderBadgeText(_snapshot);
            string verChannel = StateService.GetAppInstallChannel(_snapshot);
            bool isNonInstalled = !string.Equals(verChannel, "INSTALLED", StringComparison.Ordinal);
            Color verCol = isNonInstalled ? DarkTheme.AccentAmber : DarkTheme.AccentCyan;
            Size verSize = TextRenderer.MeasureText(g, verBadgeText, _badgeFont, new Size(180, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int vw = Math.Max(52, verSize.Width + 16);
            Rectangle verRect = new Rectangle(64 + brandSize.Width + 10, 14, vw, 22);
            using (SolidBrush vb = new SolidBrush(Color.FromArgb(isNonInstalled ? 34 : 26, verCol)))
            using (Pen vp = new Pen(Color.FromArgb(isNonInstalled ? 150 : 120, verCol), 1))
            {
                DarkTheme.FillRoundedRect(g, vb, verRect, 11);
                DarkTheme.DrawRoundedRect(g, vp, verRect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, verBadgeText, _badgeFont, verRect, verCol);

            TextRenderer.DrawText(g, "AMD AM5 Curve Optimizer", _brandSubFont, new Rectangle(65, 37, 290, 18), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            if (_snapshot == null) return;

            // Right-side Health Badge Pill
            bool isRapidCooldownHeader = _snapshot.IsRunActive &&
                StateService.IsRapidCooldownStage(StateService.ResolveDisplayStageLabel(_snapshot));
            bool showGpuTuningBadge = !_snapshot.IsRunActive && _isGpuRunActive && !string.IsNullOrEmpty(_gpuRunBadgeText);
            Color badgeCol = showGpuTuningBadge
                ? DarkTheme.AccentCyan
                : (isRapidCooldownHeader
                    ? DarkTheme.AccentAmber
                    : DarkTheme.GetStateAccentColor(_snapshot.HealthState));
            string badgeTxt = showGpuTuningBadge
                ? _gpuRunBadgeText
                : (_snapshot.HealthBadgeText ?? "READY");
            Size badgeSize = TextRenderer.MeasureText(g, badgeTxt, _badgeFont, new Size(210, 28), TextFormatFlags.NoPrefix);
            int bw = Math.Min(195, Math.Max(104, badgeSize.Width + 26));
            Rectangle badgeRect = new Rectangle(_headerPanel.Width - 20 - bw, 17, bw, 30);

            using (SolidBrush bb = new SolidBrush(Color.FromArgb(36, badgeCol)))
            using (Pen bp = new Pen(Color.FromArgb(160, badgeCol), 1))
            using (SolidBrush dot = new SolidBrush(badgeCol))
            {
                DarkTheme.FillRoundedRect(g, bb, badgeRect, 15);
                DarkTheme.DrawRoundedRect(g, bp, badgeRect, 15);
                g.FillEllipse(dot, badgeRect.X + 10, badgeRect.Y + 11, 8, 8);
            }
            TextRenderer.DrawText(g, badgeTxt, _badgeFont, new Rectangle(badgeRect.X + 21, badgeRect.Y, badgeRect.Width - 25, badgeRect.Height), badgeCol, TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);

            // CPU Identity Pill to the left of health badge (bounded right of Simple|Expert toggle at x=650)
            string cpuSummary = ComputeHeaderCpuSummary();
            int minCpuLeft = 656;
            int maxCpuW = Math.Max(90, badgeRect.X - 10 - minCpuLeft);
            Size cpuSize = TextRenderer.MeasureText(g, cpuSummary, _bodyFont, new Size(maxCpuW, 28), TextFormatFlags.NoPrefix);
            int cw = Math.Min(maxCpuW, Math.Max(110, cpuSize.Width + 22));
            Rectangle cpuRect = new Rectangle(badgeRect.X - 10 - cw, 17, cw, 30);

            using (SolidBrush cb = new SolidBrush(DarkTheme.BgCard))
            using (Pen cp = new Pen(DarkTheme.BorderBright, 1))
            {
                DarkTheme.FillRoundedRect(g, cb, cpuRect, 15);
                DarkTheme.DrawRoundedRect(g, cp, cpuRect, 15);
            }
            DarkTheme.DrawCenteredPillText(g, cpuSummary, _bodyFont, cpuRect, DarkTheme.TextPrimary, TextFormatFlags.EndEllipsis);
        }

        private string ComputeHeaderCpuSummary()
        {
            if (_snapshot == null) return "Ryzen AM5";
            bool useLiveCpu = StateService.IsCpuMismatchWithSavedState(_snapshot) || !_snapshot.State.HasState;
            string cpuName = useLiveCpu
                ? _snapshot.LiveCpu.CpuName
                : _snapshot.State.Hardware.CpuName;
            if (string.IsNullOrEmpty(cpuName)) cpuName = _snapshot.LiveCpu.CpuName;
            if (string.IsNullOrEmpty(cpuName)) cpuName = "AMD Ryzen AM5";
            cpuName = FormatShortCpuName(cpuName);
            int coreCnt = useLiveCpu
                ? (_snapshot.LiveCpu.PhysicalCores > 0 ? _snapshot.LiveCpu.PhysicalCores : _snapshot.State.Hardware.PhysicalCores)
                : (_snapshot.State.Hardware.PhysicalCores > 0 ? _snapshot.State.Hardware.PhysicalCores : _snapshot.LiveCpu.PhysicalCores);
            return coreCnt > 0
                ? string.Format(CultureInfo.InvariantCulture, "{0} • {1}C", cpuName, coreCnt)
                : cpuName;
        }

        private static string FormatShortCpuName(string raw)
        {
            string s = (raw ?? "AMD Ryzen AM5").Trim();
            s = s.Replace("AMD ", string.Empty);
            s = s.Replace(" Processor", string.Empty);
            int idxCore = s.IndexOf("-Core", StringComparison.OrdinalIgnoreCase);
            if (idxCore > 0)
            {
                int sp = s.LastIndexOf(' ', idxCore);
                if (sp > 0) s = s.Substring(0, sp).Trim();
            }
            return string.IsNullOrEmpty(s) ? "Ryzen AM5" : s;
        }

        private void BuildOnboardingPanel()
        {
            // True 3-Page Step-by-Step First-Run Wizard (centered 820px canvas inside 1080x656 dark stage)
            // --- STEP 1: Hardware Pre-Check ("Let's Check Your PC") ---
            _wizardStep1Panel = new DoubleBufferedPanel();
            _wizardStep1Panel.Location = new Point(0, 0);
            _wizardStep1Panel.Size = new Size(1080, 656);
            _wizardStep1Panel.Paint += PaintWizardStep1Panel;
            _onboardingPanel.Controls.Add(_wizardStep1Panel);

            _guidedSetupControl = new GuidedSetupControl();
            _guidedSetupControl.Location = new Point(130, 148);
            _guidedSetupControl.Size = new Size(820, 336);
            _wizardStep1Panel.Controls.Add(_guidedSetupControl);

            _btnWizardStep1Primary = new PillButton();
            _btnWizardStep1Primary.Text = "Show Me How to Fix in BIOS →";
            _btnWizardStep1Primary.Font = _wizardCtaFont;
            _btnWizardStep1Primary.IsPrimary = true;
            _btnWizardStep1Primary.AccentColor = DarkTheme.AccentCyan;
            _btnWizardStep1Primary.CornerRadius = 10;
            _btnWizardStep1Primary.Location = new Point(380, 514);
            _btnWizardStep1Primary.Size = new Size(320, 48);
            _btnWizardStep1Primary.Click += delegate
            {
                HardwareAdvisorReport rep = (_snapshot != null) ? _snapshot.AdvisorReport : null;
                bool needsBios = rep != null && rep.NeedsAnyBiosChange;
                SetWizardStep(needsBios ? 2 : 3);
            };
            _wizardStep1Panel.Controls.Add(_btnWizardStep1Primary);

            // --- STEP 2: Quick BIOS Setup + Phone QR (Option 1 — OR — Option 2) ---
            _wizardStep2Panel = new DoubleBufferedPanel();
            _wizardStep2Panel.Location = new Point(0, 0);
            _wizardStep2Panel.Size = new Size(1080, 656);
            _wizardStep2Panel.Visible = false;
            _wizardStep2Panel.Paint += PaintWizardStep2Panel;
            _onboardingPanel.Controls.Add(_wizardStep2Panel);

            // Left Card: Option 1 (84..580, 496x434)
            _wizardBiosGuide = new WizardBiosGuideControl();
            _wizardBiosGuide.Location = new Point(84, 92);
            _wizardBiosGuide.Size = new Size(496, 434);
            _wizardStep2Panel.Controls.Add(_wizardBiosGuide);

            // Right Card: Option 2 (644..996, 352x434)
            _onboardingQrCard = new DoubleBufferedPanel();
            _onboardingQrCard.Location = new Point(644, 92);
            _onboardingQrCard.Size = new Size(352, 434);
            _onboardingQrCard.Paint += PaintOnboardingQrCard;
            _wizardStep2Panel.Controls.Add(_onboardingQrCard);

            _onboardingQrDisplay = new QrDisplayControl();
            _onboardingQrDisplay.EmptyText = "Phone BIOS QR\nready on Wi-Fi";
            _onboardingQrDisplay.Location = new Point(76, 120);
            _onboardingQrDisplay.Size = new Size(200, 200);
            _onboardingQrDisplay.Cursor = Cursors.Hand;
            _onboardingQrDisplay.Click += delegate { CopyOnboardingQrPayload(); };
            _onboardingQrCard.Controls.Add(_onboardingQrDisplay);

            _lblOnboardingQrUrl = new Label();
            _lblOnboardingQrUrl.UseMnemonic = false;
            _lblOnboardingQrUrl.AutoEllipsis = true;
            _lblOnboardingQrUrl.Font = _monoFont;
            _lblOnboardingQrUrl.ForeColor = DarkTheme.AccentCyan;
            _lblOnboardingQrUrl.BackColor = Color.Transparent;
            _lblOnboardingQrUrl.TextAlign = ContentAlignment.MiddleCenter;
            _lblOnboardingQrUrl.Location = new Point(16, 330);
            _lblOnboardingQrUrl.Size = new Size(320, 22);
            _onboardingQrCard.Controls.Add(_lblOnboardingQrUrl);

            _btnOnboardingCopyQr = new PillButton();
            _btnOnboardingCopyQr.Text = "Copy Phone Link";
            _btnOnboardingCopyQr.Font = _smallFont;
            _btnOnboardingCopyQr.AccentColor = DarkTheme.AccentCyan;
            _btnOnboardingCopyQr.CornerRadius = 8;
            _btnOnboardingCopyQr.Location = new Point(86, 364);
            _btnOnboardingCopyQr.Size = new Size(180, 36);
            _btnOnboardingCopyQr.Click += delegate { CopyOnboardingQrPayload(); };
            _onboardingQrCard.Controls.Add(_btnOnboardingCopyQr);

            _btnWizardStep2Back = new PillButton();
            _btnWizardStep2Back.Text = "← Back";
            _btnWizardStep2Back.Font = _btnFont;
            _btnWizardStep2Back.AccentColor = DarkTheme.TextSecondary;
            _btnWizardStep2Back.CornerRadius = 9;
            _btnWizardStep2Back.Location = new Point(84, 550);
            _btnWizardStep2Back.Size = new Size(116, 44);
            _btnWizardStep2Back.Click += delegate { SetWizardStep(1); };
            _wizardStep2Panel.Controls.Add(_btnWizardStep2Back);

            _btnWizardStep2Verify = new PillButton();
            _btnWizardStep2Verify.Text = "↻ Already Changed in BIOS? Re-Check Now";
            _btnWizardStep2Verify.Font = _btnFont;
            _btnWizardStep2Verify.IsPrimary = false;
            _btnWizardStep2Verify.AccentColor = DarkTheme.AccentGreen;
            _btnWizardStep2Verify.CornerRadius = 10;
            _btnWizardStep2Verify.Location = new Point(214, 550);
            _btnWizardStep2Verify.Size = new Size(554, 44);
            _btnWizardStep2Verify.Click += OnWizardStep2VerifyBiosClicked;
            _wizardStep2Panel.Controls.Add(_btnWizardStep2Verify);

            _btnWizardStep2Next = new PillButton();
            _btnWizardStep2Next.Text = "Skip BIOS Setup...";
            _btnWizardStep2Next.Font = _btnFont;
            _btnWizardStep2Next.IsPrimary = false;
            _btnWizardStep2Next.IsMutedGated = true;
            _btnWizardStep2Next.AccentColor = DarkTheme.AccentCyan;
            _btnWizardStep2Next.CornerRadius = 9;
            _btnWizardStep2Next.Location = new Point(782, 550);
            _btnWizardStep2Next.Size = new Size(214, 44);
            _btnWizardStep2Next.Click += delegate
            {
                HardwareAdvisorReport rep = (_snapshot != null) ? _snapshot.AdvisorReport : null;
                bool needsBios = rep != null && rep.NeedsAnyBiosChange;
                if (needsBios)
                {
                    using (BiosSkipWarningDialog dlg = new BiosSkipWarningDialog(rep, false))
                    {
                        dlg.ShowDialog(this);
                        if (!dlg.SkipConfirmed)
                        {
                            return;
                        }
                    }
                }
                SetWizardStep(3);
            };
            _wizardStep2Panel.Controls.Add(_btnWizardStep2Next);

            // --- STEP 3: Pick Your Time Span ("What Kind of Undervolt Would You Like?" or Existing-Tune Pathway) ---
            _wizardStep3Panel = new DoubleBufferedPanel();
            _wizardStep3Panel.Location = new Point(0, 0);
            _wizardStep3Panel.Size = new Size(1080, 656);
            _wizardStep3Panel.Visible = false;
            _wizardStep3Panel.Paint += PaintWizardStep3Panel;
            _onboardingPanel.Controls.Add(_wizardStep3Panel);

            _btnWizardModeDeepen = new PillButton();
            _btnWizardModeDeepen.Text = "Deepen Current Tune";
            _btnWizardModeDeepen.Font = _btnFont;
            _btnWizardModeDeepen.AccentColor = DarkTheme.AccentGreen;
            _btnWizardModeDeepen.CornerRadius = 9;
            _btnWizardModeDeepen.Location = new Point(316, 104);
            _btnWizardModeDeepen.Size = new Size(218, 36);
            _btnWizardModeDeepen.Visible = false;
            _btnWizardModeDeepen.Click += delegate
            {
                SetWizardStartFreshForTest(false);
            };
            _wizardStep3Panel.Controls.Add(_btnWizardModeDeepen);

            _btnWizardModeFresh = new PillButton();
            _btnWizardModeFresh.Text = "Start Fresh (CO = 0)";
            _btnWizardModeFresh.Font = _btnFont;
            _btnWizardModeFresh.AccentColor = DarkTheme.AccentCyan;
            _btnWizardModeFresh.CornerRadius = 9;
            _btnWizardModeFresh.Location = new Point(546, 104);
            _btnWizardModeFresh.Size = new Size(218, 36);
            _btnWizardModeFresh.Visible = false;
            _btnWizardModeFresh.Click += delegate
            {
                SetWizardStartFreshForTest(true);
            };
            _wizardStep3Panel.Controls.Add(_btnWizardModeFresh);

            string[,] spans = new string[,]
            {
                { "Express",   "Quick",     "~30 min",  "Fast safe boost",          "" },
                { "Standard",  "Standard",  "~2 hours", "Best for daily gaming",    "★ Popular" },
                { "Overnight", "Overnight", "~8 hours", "Deep tune while you sleep","" },
                { "FullWeek",  "Full Week", "~5 days",  "Maximum marathon test",    "" }
            };
            _wizardTimeCards = new WizardTimeSpanCard[4];
            for (int i = 0; i < 4; i++)
            {
                string pKey = spans[i, 0];
                WizardTimeSpanCard tc = new WizardTimeSpanCard();
                tc.ProfileKey = pKey;
                tc.DisplayTitle = spans[i, 1];
                tc.DurationText = spans[i, 2];
                tc.SubtitleText = spans[i, 3];
                tc.BadgeText = spans[i, 4];
                tc.Location = new Point(130 + (i * 208), 152);
                tc.Size = new Size(194, 232);
                tc.Click += delegate
                {
                    if (tc.IsCompletedLocked) return;
                    _onboardingSelectedProfile = pKey;
                    _selectedTuneProfile = pKey;
                    UpdateOnboardingPresetSelection();
                };
                _wizardTimeCards[i] = tc;
                _wizardStep3Panel.Controls.Add(tc);
            }

            _btnOnboardingStart = new PillButton();
            _btnOnboardingStart.Text = "▶ Let It Rip — Start Standard";
            _btnOnboardingStart.Font = _wizardCtaFont;
            _btnOnboardingStart.IsPrimary = true;
            _btnOnboardingStart.AccentColor = DarkTheme.AccentCyan;
            _btnOnboardingStart.CornerRadius = 12;
            _btnOnboardingStart.Location = new Point(356, 434);
            _btnOnboardingStart.Size = new Size(368, 54);
            _btnOnboardingStart.Click += delegate
            {
                bool hasExisting = HasExistingMatchingCompletedTune();
                if (hasExisting && !_wizardExistingStartFresh)
                {
                    int curRank;
                    string nextProf;
                    bool canDeepen = CanWizardDeepenExistingTune(out curRank, out nextProf);
                    if (curRank >= 4)
                    {
                        DismissOnboardingPreference();
                        SelectTab(0);
                        return;
                    }
                    if (canDeepen)
                    {
                        _selectedTuneProfile = _onboardingSelectedProfile;
                        _deepenMode = true;
                        _resumeInterruptedMode = false;
                        DismissOnboardingPreference();
                        SelectTab(1);
                        OnLaunchTuneClicked(_btnLaunchTune, EventArgs.Empty);
                        return;
                    }
                }
                _selectedTuneProfile = _onboardingSelectedProfile;
                _deepenMode = false;
                _resumeInterruptedMode = false;
                DismissOnboardingPreference();
                SelectTab(1);
                OnLaunchTuneClicked(_btnLaunchTune, EventArgs.Empty);
            };
            _wizardStep3Panel.Controls.Add(_btnOnboardingStart);

            _btnOnboardingKeepCurrent = new PillButton();
            _btnOnboardingKeepCurrent.Text = "Keep Current Tune";
            _btnOnboardingKeepCurrent.Font = _btnFont;
            _btnOnboardingKeepCurrent.AccentColor = DarkTheme.TextSecondary;
            _btnOnboardingKeepCurrent.CornerRadius = 9;
            _btnOnboardingKeepCurrent.Location = new Point(430, 488);
            _btnOnboardingKeepCurrent.Size = new Size(220, 36);
            _btnOnboardingKeepCurrent.Visible = false;
            _btnOnboardingKeepCurrent.Click += delegate
            {
                DismissOnboardingPreference();
                SelectTab(0);
            };
            _wizardStep3Panel.Controls.Add(_btnOnboardingKeepCurrent);

            _btnWizardStep3Back = new PillButton();
            _btnWizardStep3Back.Text = "← Back";
            _btnWizardStep3Back.Font = _btnFont;
            _btnWizardStep3Back.AccentColor = DarkTheme.TextSecondary;
            _btnWizardStep3Back.CornerRadius = 9;
            _btnWizardStep3Back.Location = new Point(130, 556);
            _btnWizardStep3Back.Size = new Size(124, 44);
            _btnWizardStep3Back.Click += delegate
            {
                HardwareAdvisorReport rep = (_snapshot != null) ? _snapshot.AdvisorReport : null;
                bool needsBios = rep != null && rep.NeedsAnyBiosChange;
                SetWizardStep(needsBios ? 2 : 1);
            };
            _wizardStep3Panel.Controls.Add(_btnWizardStep3Back);
        }

        private void PaintWizardStep1Panel(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            HardwareAdvisorReport rep = (_snapshot != null) ? _snapshot.AdvisorReport : null;
            bool isCpuUpgrade = IsCpuUpgradeWizardMode();
            string cpu = FormatShortCpuName(
                isCpuUpgrade && _snapshot != null && _snapshot.LiveCpu != null && !string.IsNullOrEmpty(_snapshot.LiveCpu.CpuName)
                    ? _snapshot.LiveCpu.CpuName
                    : (rep != null ? rep.CpuName : (_snapshot != null ? _snapshot.LiveCpu.CpuName : "Ryzen AM5")));
            string board = (rep != null && !string.IsNullOrEmpty(rep.MbName)) ? rep.MbName : "AM5 Motherboard";
            string prevCpu = GetPreviousCpuShortName();

            string step1Title = isCpuUpgrade
                ? string.Format(CultureInfo.InvariantCulture, "New CPU Detected: {0}!", cpu)
                : "Let's Check Your PC";
            TextRenderer.DrawText(
                g,
                step1Title,
                _wizardTitleFont,
                new Rectangle(100, 30, 880, 38),
                DarkTheme.TextPrimary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            string hwSub;
            if (isCpuUpgrade)
            {
                hwSub = !string.IsNullOrEmpty(prevCpu)
                    ? string.Format(CultureInfo.InvariantCulture, "Upgraded from {0} (old profiles saved)  •  {1}", prevCpu, board)
                    : string.Format(CultureInfo.InvariantCulture, "New processor installed  •  {0}", board);
            }
            else
            {
                hwSub = string.Format(CultureInfo.InvariantCulture, "{0}  •  {1}", cpu, board);
            }
            TextRenderer.DrawText(
                g,
                hwSub,
                _wizardSubFont,
                new Rectangle(100, 72, 880, 26),
                DarkTheme.TextSecondary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Centered Status Pill at y = 112
            bool needsBios = rep != null && rep.NeedsAnyBiosChange;
            bool hasExistingTune = HasExistingMatchingCompletedTune();
            int nChanges = (rep != null && rep.NeedsBiosChangeCount > 0) ? rep.NeedsBiosChangeCount : 1;
            string pillText;
            if (isCpuUpgrade)
            {
                pillText = needsBios
                    ? (nChanges == 1
                        ? "⚠ CPU upgrade check: 1 BIOS setting recommended before tuning"
                        : string.Format(CultureInfo.InvariantCulture, "⚠ CPU upgrade check: {0} BIOS settings recommended before tuning", nChanges))
                    : string.Format(CultureInfo.InvariantCulture, "✓ BIOS ready for your new {0} — old CO safely paused at 0", cpu);
            }
            else
            {
                pillText = needsBios
                    ? (nChanges == 1
                        ? "⚠ 1 quick BIOS change recommended before tuning"
                        : string.Format(CultureInfo.InvariantCulture, "⚠ {0} quick BIOS changes recommended before tuning", nChanges))
                    : (hasExistingTune
                        ? ("✓ Active Tune: " + FormatExistingTuneSummary() + "  •  Hardware checks look great")
                        : "✓ All hardware checks look great — ready to tune!");
            }
            Color pillAccent = needsBios ? DarkTheme.AccentAmber : DarkTheme.AccentGreen;
            Color pillTextCol = needsBios ? Color.FromArgb(251, 191, 36) : DarkTheme.AccentGreen;

            Size pillSz = TextRenderer.MeasureText(g, pillText, _badgeFont, new Size(760, 26), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int pillW = Math.Min(780, Math.Max(260, pillSz.Width + 28));
            Rectangle pillRect = new Rectangle((1080 - pillW) / 2, 112, pillW, 26);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(needsBios ? 30 : 26, pillAccent)))
            using (Pen pp = new Pen(Color.FromArgb(145, pillAccent), 1.0f))
            {
                DarkTheme.FillRoundedRect(g, pb, pillRect, 13);
                DarkTheme.DrawRoundedRect(g, pp, pillRect, 13);
            }
            DarkTheme.DrawCenteredPillText(g, pillText, _badgeFont, pillRect, pillTextCol, TextFormatFlags.EndEllipsis);
        }

        private void PaintWizardStep2Panel(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            bool isCpuUpgrade = IsCpuUpgradeWizardMode();
            TextRenderer.DrawText(
                g,
                isCpuUpgrade ? "Quick BIOS Setup — New CPU" : "Quick BIOS Setup",
                _wizardTitleFont,
                new Rectangle(84, 16, 912, 36),
                DarkTheme.TextPrimary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            TextRenderer.DrawText(
                g,
                isCpuUpgrade
                    ? "Swapping CPUs often resets BIOS — snap a photo OR scan the QR code first:"
                    : "This app closes when you restart — snap a photo OR scan the QR code first:",
                _wizardSubFont,
                new Rectangle(84, 54, 912, 24),
                DarkTheme.TextSecondary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Center "OR" Architectural Bridge (x = 580..644, centered at x = 612, y = 309)
            using (Pen linePen = new Pen(DarkTheme.BorderBright, 1.0f))
            {
                g.DrawLine(linePen, 612, 130, 612, 282);
                g.DrawLine(linePen, 612, 336, 612, 488);
            }
            Rectangle orMedallion = new Rectangle(592, 289, 40, 40);
            using (SolidBrush orb = new SolidBrush(DarkTheme.BgElevated))
            using (Pen orp = new Pen(Color.FromArgb(140, DarkTheme.AccentCyan), 1.5f))
            {
                g.FillEllipse(orb, orMedallion);
                g.DrawEllipse(orp, orMedallion);
            }
            DarkTheme.DrawCenteredPillText(g, "OR", _btnFont, orMedallion, DarkTheme.TextPrimary);
        }

        private void OnWizardStep2VerifyBiosClicked(object sender, EventArgs e)
        {
            if (_btnWizardStep2Verify == null || !_btnWizardStep2Verify.Enabled) return;
            if (_snapshot != null && _snapshot.State != null && _snapshot.State.IsSampleShowcase)
            {
                _btnWizardStep2Verify.ShowTransientFeedback("✓ Sample Preview", DarkTheme.AccentGreen, 1800);
                return;
            }

            _btnWizardStep2Verify.Enabled = false;
            _btnWizardStep2Verify.Text = "Checking Ryzen BIOS & SMU (Approve UAC)...";
            Update();

            string repoRoot = _repoRoot;
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool ok = StateService.LaunchElevatedSmuHardwareProbe(repoRoot, out err);
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            _btnWizardStep2Verify.Enabled = true;
                            _btnWizardStep2Verify.Text = "↻ Already Changed in BIOS? Re-Check Now";
                            if (ok)
                            {
                                StateService.InvalidateLiveCpuCache();
                                RefreshData(true);
                                HardwareAdvisorReport updatedRep = (_snapshot != null) ? _snapshot.AdvisorReport : null;
                                if (updatedRep != null && !updatedRep.NeedsAnyBiosChange)
                                {
                                    _btnWizardStep2Verify.ShowTransientFeedback("✓ BIOS Verified!", DarkTheme.AccentGreen, 1800);
                                    SetWizardStep(3);
                                }
                                else
                                {
                                    _btnWizardStep2Verify.ShowTransientFeedback("Still Needed — See Step 2 Above", DarkTheme.AccentAmber, 2600);
                                }
                            }
                            else
                            {
                                bool wasCancelled = StateService.IsUserCancelledError(err);
                                _btnWizardStep2Verify.ShowTransientFeedback(
                                    wasCancelled ? "Cancelled" : "Check Failed",
                                    wasCancelled ? DarkTheme.AccentAmber : DarkTheme.AccentRed,
                                    2400);
                                if (!wasCancelled && !string.IsNullOrEmpty(err))
                                {
                                    MessageBox.Show(
                                        this,
                                        "Could not verify Ryzen SMU settings:\n\n" + err,
                                        "Undervolty — BIOS Re-Check",
                                        MessageBoxButtons.OK,
                                        MessageBoxIcon.Warning);
                                }
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void PaintWizardStep3Panel(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            if (HasExistingMatchingCompletedTune())
            {
                TextRenderer.DrawText(
                    g,
                    "You Already Have a Working Tune",
                    _wizardTitleFont,
                    new Rectangle(100, 20, 880, 36),
                    DarkTheme.TextPrimary,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                string activePillText = "✓ Active: " + FormatExistingTuneSummary() + "  •  Saved safely in Profiles";
                Size pillSz = TextRenderer.MeasureText(g, activePillText, _badgeFont, new Size(760, 26), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int pillW = Math.Min(780, Math.Max(260, pillSz.Width + 28));
                Rectangle pillRect = new Rectangle((1080 - pillW) / 2, 62, pillW, 26);
                using (SolidBrush pb = new SolidBrush(Color.FromArgb(26, DarkTheme.AccentGreen)))
                using (Pen pp = new Pen(Color.FromArgb(145, DarkTheme.AccentGreen), 1.0f))
                {
                    DarkTheme.FillRoundedRect(g, pb, pillRect, 13);
                    DarkTheme.DrawRoundedRect(g, pp, pillRect, 13);
                }
                DarkTheme.DrawCenteredPillText(g, activePillText, _badgeFont, pillRect, DarkTheme.AccentGreen, TextFormatFlags.EndEllipsis);
                return;
            }

            bool isCpuUpgrade = IsCpuUpgradeWizardMode();
            string step3Title;
            string step3Sub;
            if (isCpuUpgrade)
            {
                string liveCpuShort = (_snapshot != null && _snapshot.LiveCpu != null && !string.IsNullOrEmpty(_snapshot.LiveCpu.CpuName))
                    ? FormatShortCpuName(_snapshot.LiveCpu.CpuName)
                    : "New CPU";
                string prevCpuShort = GetPreviousCpuShortName();
                step3Title = string.Format(CultureInfo.InvariantCulture, "Tune Your New {0}", liveCpuShort);
                step3Sub = !string.IsNullOrEmpty(prevCpuShort)
                    ? string.Format(CultureInfo.InvariantCulture, "Every chip is unique — your {0} profiles stay safe in Profiles.", prevCpuShort)
                    : "Every chip is unique — pick a time span and hit Start!";
            }
            else
            {
                step3Title = "What Kind of Undervolt Would You Like?";
                step3Sub = "Pick a time span and hit Start. A few restarts are normal — it resumes automatically!";
            }

            TextRenderer.DrawText(
                g,
                step3Title,
                _wizardTitleFont,
                new Rectangle(100, 42, 880, 38),
                DarkTheme.TextPrimary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            TextRenderer.DrawText(
                g,
                step3Sub,
                _wizardSubFont,
                new Rectangle(110, 88, 860, 28),
                DarkTheme.TextSecondary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        private void PaintOnboardingQrCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle r = new Rectangle(0, 0, _onboardingQrCard.Width - 1, _onboardingQrCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bd = new Pen(Color.FromArgb(95, DarkTheme.AccentGreen), 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 14);
                DarkTheme.DrawRoundedRect(g, bd, r, 14);
            }

            string opt2Text = "OPTION 2  •  PHONE CHECKLIST";
            Size opt2Sz = TextRenderer.MeasureText(g, opt2Text, _badgeFont, new Size(310, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int opt2W = Math.Min(_onboardingQrCard.Width - 36, Math.Max(180, opt2Sz.Width + 20));
            Rectangle opt2Rect = new Rectangle((_onboardingQrCard.Width - opt2W) / 2, 14, opt2W, 22);
            using (SolidBrush o2b = new SolidBrush(Color.FromArgb(28, DarkTheme.AccentGreen)))
            using (Pen o2p = new Pen(Color.FromArgb(140, DarkTheme.AccentGreen), 1))
            {
                DarkTheme.FillRoundedRect(g, o2b, opt2Rect, 11);
                DarkTheme.DrawRoundedRect(g, o2p, opt2Rect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, opt2Text, _badgeFont, opt2Rect, DarkTheme.AccentGreen, TextFormatFlags.EndEllipsis);

            TextRenderer.DrawText(
                g,
                "Scan With Your Phone",
                _wizardCtaFont,
                new Rectangle(16, 46, _onboardingQrCard.Width - 32, 26),
                DarkTheme.TextPrimary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            TextRenderer.DrawText(
                g,
                "Opens an interactive guide on your phone that stays open while restarting.",
                _bodyFont,
                new Rectangle(20, 74, _onboardingQrCard.Width - 40, 38),
                DarkTheme.TextSecondary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
        }

        private bool HasExistingMatchingCompletedTune()
        {
            return _snapshot != null &&
                _snapshot.State != null &&
                _snapshot.State.HasState &&
                string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase) &&
                (_snapshot.State.IsSampleShowcase || (_snapshot.CpuMatch != null && _snapshot.CpuMatch.Matches)) &&
                _snapshot.State.Cores != null &&
                _snapshot.State.Cores.Count > 0;
        }

        private bool CanWizardDeepenExistingTune(out int currentRank, out string nextProfileKey)
        {
            currentRank = 0;
            nextProfileKey = "Standard";
            if (!HasExistingMatchingCompletedTune()) return false;

            currentRank = StateService.GetProfileRank(_snapshot.State.ProfileName);
            if (currentRank == 1) nextProfileKey = "Standard";
            else if (currentRank == 2) nextProfileKey = "Overnight";
            else nextProfileKey = "FullWeek";

            return (_snapshot.State.HasBaselineAndPbo || _snapshot.State.IsSampleShowcase) &&
                currentRank >= 1 &&
                currentRank < 4;
        }

        private string FormatExistingTuneSummary()
        {
            if (_snapshot == null || _snapshot.State == null) return "Active Tune";
            string span = FormatWizardSpanName(_snapshot.State.ProfileName);
            List<CoreRecord> cores = _snapshot.State.Cores;
            if (cores == null || cores.Count == 0) return span;

            double sum = 0.0;
            for (int i = 0; i < cores.Count; i++)
            {
                sum += cores[i].FinalRecommendedCo;
            }
            double avg = sum / cores.Count;
            string avgStr = avg > 0.05
                ? string.Format(CultureInfo.InvariantCulture, "+{0:F1} CO", avg)
                : string.Format(CultureInfo.InvariantCulture, "{0:F1} CO", avg);
            return string.Format(CultureInfo.InvariantCulture, "{0} ({1})", span, avgStr);
        }

        private void SyncExistingTuneWizardDefaults()
        {
            if (!HasExistingMatchingCompletedTune())
            {
                if (!string.IsNullOrEmpty(_lastWizardTuneKey))
                {
                    _onboardingSelectedProfile = "Standard";
                }
                _lastWizardTuneKey = string.Empty;
                _wizardExistingStartFresh = false;
                _wizardExistingModeOverridden = false;
                return;
            }

            UndervoltyState st = _snapshot.State;
            string cpuName = (st.Hardware != null && !string.IsNullOrEmpty(st.Hardware.CpuName)) ? st.Hardware.CpuName : string.Empty;
            string tuneKey = string.Format(
                CultureInfo.InvariantCulture,
                "{0}|{1}|{2}|{3}",
                cpuName,
                st.ProfileName ?? string.Empty,
                st.CompletedUtc ?? string.Empty,
                st.HasBaselineAndPbo ? 1 : 0);

            int curRank;
            string nextProf;
            bool canDeepen = CanWizardDeepenExistingTune(out curRank, out nextProf);

            if (!string.Equals(_lastWizardTuneKey, tuneKey, StringComparison.Ordinal) || !_wizardExistingModeOverridden)
            {
                _lastWizardTuneKey = tuneKey;
                _wizardExistingStartFresh = !(canDeepen || curRank >= 4);
                if (canDeepen)
                {
                    _onboardingSelectedProfile = nextProf;
                }
                else if (curRank >= 4)
                {
                    _onboardingSelectedProfile = "FullWeek";
                }
                else
                {
                    _onboardingSelectedProfile = StateService.GetProfileRank(st.ProfileName) >= 1 ? st.ProfileName : "Standard";
                }
            }
            else if (!_wizardExistingStartFresh && canDeepen && StateService.GetProfileRank(_onboardingSelectedProfile) <= curRank)
            {
                _onboardingSelectedProfile = nextProf;
            }
        }

        private static string FormatWizardSpanName(string profileKey)
        {
            if (string.Equals(profileKey, "Express", StringComparison.OrdinalIgnoreCase)) return "Quick";
            if (string.Equals(profileKey, "Overnight", StringComparison.OrdinalIgnoreCase)) return "Overnight";
            if (string.Equals(profileKey, "FullWeek", StringComparison.OrdinalIgnoreCase)) return "Full Week";
            return "Standard";
        }

        private int ResolveEffectiveCoreCountForEstimates()
        {
            if (_snapshot != null)
            {
                if (_snapshot.LiveCpu != null && _snapshot.LiveCpu.PhysicalCores > 0)
                {
                    return _snapshot.LiveCpu.PhysicalCores;
                }
                if (_snapshot.State != null && _snapshot.State.Hardware != null && _snapshot.State.Hardware.PhysicalCores > 0)
                {
                    return _snapshot.State.Hardware.PhysicalCores;
                }
            }
            return 6;
        }

        private bool ResolveCurveShaperSupportedForEstimates()
        {
            if (_snapshot == null) return false;
            if (_snapshot.AdvisorReport != null && _snapshot.AdvisorReport.CurveShaperSupported) return true;
            if (_snapshot.LiveCpu != null && _snapshot.LiveCpu.CurveShaperSupported) return true;
            if (_snapshot.State != null && _snapshot.State.Hardware != null && _snapshot.State.Hardware.CurveShaperSupported) return true;
            return false;
        }

        private void UpdateSpeedCardDurationEstimates(bool simpleMode)
        {
            if (_speedCards == null || _speedCards.Length < 4) return;
            int physCores = ResolveEffectiveCoreCountForEstimates();
            bool csSup = ResolveCurveShaperSupportedForEstimates();
            bool cpuMismatch = _snapshot != null && _snapshot.State != null && _snapshot.State.HasState && _snapshot.CpuMatch != null && !_snapshot.CpuMatch.Matches;
            int curDoneRank = 0;
            string nextProf;
            bool canDeepenAny = !cpuMismatch && CanWizardDeepenExistingTune(out curDoneRank, out nextProf);
            bool applyDeepen = canDeepenAny && _deepenMode && !_resumeInterruptedMode;
            for (int i = 0; i < _speedCards.Length; i++)
            {
                SpeedProfileCard card = _speedCards[i];
                if (card == null) continue;
                int cardRank = StateService.GetProfileRank(card.ProfileKey);
                bool skipDisc = applyDeepen && cardRank > curDoneRank;
                card.DurationText = StateService.FormatProfileDurationEstimate(
                    card.ProfileKey,
                    physCores,
                    csSup,
                    skipDisc,
                    simpleMode);
            }
        }

        private void UpdateOnboardingPresetSelection()
        {
            bool hasExisting = HasExistingMatchingCompletedTune();
            int curRank;
            string nextProf;
            bool canDeepen = CanWizardDeepenExistingTune(out curRank, out nextProf);
            bool isMaxDepth = hasExisting && curRank >= 4;
            int physCores = ResolveEffectiveCoreCountForEstimates();
            bool csSup = ResolveCurveShaperSupportedForEstimates();

            if (_btnWizardModeDeepen != null)
            {
                _btnWizardModeDeepen.Visible = hasExisting;
                _btnWizardModeDeepen.Text = isMaxDepth ? "✓ Full Week Complete" : "Deepen Current Tune";
                _btnWizardModeDeepen.Enabled = canDeepen || isMaxDepth;
                _btnWizardModeDeepen.Selected = hasExisting && !_wizardExistingStartFresh;
            }
            if (_btnWizardModeFresh != null)
            {
                _btnWizardModeFresh.Visible = hasExisting;
                _btnWizardModeFresh.Text = "Start Fresh (CO = 0)";
                _btnWizardModeFresh.Enabled = true;
                _btnWizardModeFresh.Selected = hasExisting && _wizardExistingStartFresh;
            }

            if (_wizardTimeCards != null)
            {
                int cardY = hasExisting ? 156 : 152;
                for (int i = 0; i < _wizardTimeCards.Length; i++)
                {
                    WizardTimeSpanCard tc = _wizardTimeCards[i];
                    if (tc == null) continue;
                    tc.Location = new Point(130 + (i * 208), cardY);
                    int cardRank = StateService.GetProfileRank(tc.ProfileKey);
                    bool skipDisc = hasExisting && !_wizardExistingStartFresh && canDeepen && cardRank > curRank;
                    tc.DurationText = StateService.FormatProfileDurationEstimate(
                        tc.ProfileKey,
                        physCores,
                        csSup,
                        skipDisc,
                        true);

                    if (!hasExisting)
                    {
                        tc.IsCompletedLocked = false;
                        tc.IsCurrentActiveTier = false;
                        tc.BadgeText = string.Equals(tc.ProfileKey, "Standard", StringComparison.OrdinalIgnoreCase) ? "★ Popular" : string.Empty;
                        tc.BadgeAccentColor = DarkTheme.AccentCyan;
                        tc.Selected = string.Equals(tc.ProfileKey, _onboardingSelectedProfile, StringComparison.OrdinalIgnoreCase);
                    }
                    else if (!_wizardExistingStartFresh)
                    {
                        bool locked = cardRank <= curRank;
                        tc.IsCompletedLocked = locked;
                        tc.IsCurrentActiveTier = (cardRank == curRank);
                        if (locked)
                        {
                            tc.Selected = false;
                            tc.BadgeText = (cardRank == curRank) ? "✓ Current Tune" : "✓ Done";
                            tc.BadgeAccentColor = (cardRank == curRank) ? DarkTheme.AccentGreen : DarkTheme.TextMuted;
                        }
                        else
                        {
                            tc.BadgeText = (cardRank == curRank + 1) ? "★ Next Step" : string.Empty;
                            tc.BadgeAccentColor = DarkTheme.AccentGreen;
                            tc.Selected = string.Equals(tc.ProfileKey, _onboardingSelectedProfile, StringComparison.OrdinalIgnoreCase);
                        }
                    }
                    else
                    {
                        tc.IsCompletedLocked = false;
                        tc.IsCurrentActiveTier = false;
                        if (cardRank == curRank)
                        {
                            tc.BadgeText = "Current Tier";
                            tc.BadgeAccentColor = DarkTheme.AccentGreen;
                        }
                        else if (cardRank == 2)
                        {
                            tc.BadgeText = "★ Popular";
                            tc.BadgeAccentColor = DarkTheme.AccentCyan;
                        }
                        else
                        {
                            tc.BadgeText = string.Empty;
                            tc.BadgeAccentColor = DarkTheme.AccentCyan;
                        }
                        tc.Selected = string.Equals(tc.ProfileKey, _onboardingSelectedProfile, StringComparison.OrdinalIgnoreCase);
                    }
                    tc.Invalidate();
                }
            }

            if (_btnOnboardingStart != null)
            {
                if (!hasExisting)
                {
                    _btnOnboardingStart.Location = new Point(356, 434);
                    _btnOnboardingStart.Size = new Size(368, 54);
                    _btnOnboardingStart.AccentColor = DarkTheme.AccentCyan;
                    _btnOnboardingStart.Text = "▶ Let It Rip — Start " + FormatWizardSpanName(_onboardingSelectedProfile);
                }
                else if (!_wizardExistingStartFresh && isMaxDepth)
                {
                    _btnOnboardingStart.Location = new Point(346, 424);
                    _btnOnboardingStart.Size = new Size(388, 52);
                    _btnOnboardingStart.AccentColor = DarkTheme.AccentGreen;
                    _btnOnboardingStart.Text = "✓ Keep Full Week Tune";
                }
                else if (!_wizardExistingStartFresh && canDeepen)
                {
                    _btnOnboardingStart.Location = new Point(346, 424);
                    _btnOnboardingStart.Size = new Size(388, 52);
                    _btnOnboardingStart.AccentColor = DarkTheme.AccentCyan;
                    _btnOnboardingStart.Text = "▶ Deepen to " + FormatWizardSpanName(_onboardingSelectedProfile);
                }
                else
                {
                    _btnOnboardingStart.Location = new Point(346, 424);
                    _btnOnboardingStart.Size = new Size(388, 52);
                    _btnOnboardingStart.AccentColor = DarkTheme.AccentCyan;
                    _btnOnboardingStart.Text = "▶ Start Fresh — " + FormatWizardSpanName(_onboardingSelectedProfile);
                }
            }

            if (_btnOnboardingKeepCurrent != null)
            {
                _btnOnboardingKeepCurrent.Visible = hasExisting && !(!_wizardExistingStartFresh && isMaxDepth);
            }
        }

        private void BindOnboardingUi()
        {
            if (_snapshot == null || _onboardingPanel == null) return;
            HardwareAdvisorReport rep = _snapshot.AdvisorReport ?? HardwareAdvisor.BuildReport(_snapshot, _uiPrefs, false);
            SyncExistingTuneWizardDefaults();

            if (_guidedSetupControl != null)
            {
                _guidedSetupControl.SetReport(rep, _snapshot.BiosGuide);
            }
            if (_wizardBiosGuide != null)
            {
                _wizardBiosGuide.SetReport(rep);
            }

            bool needsBios = rep != null && rep.NeedsAnyBiosChange;
            bool hasExisting = HasExistingMatchingCompletedTune();
            bool isCpuUpgrade = IsCpuUpgradeWizardMode();
            if (_btnWizardSkip != null)
            {
                if (isCpuUpgrade)
                {
                    _btnWizardSkip.IsMutedGated = true;
                    _btnWizardSkip.Text = "Skip for Now...";
                }
                else
                {
                    _btnWizardSkip.IsMutedGated = needsBios;
                    _btnWizardSkip.Text = (hasExisting && !needsBios) ? "Back to App →" : "Skip Setup →";
                }
            }
            if (_btnWizardStep1Primary != null)
            {
                if (isCpuUpgrade)
                {
                    _btnWizardStep1Primary.Text = needsBios ? "Show BIOS Steps for New CPU →" : "Pick Tune for New CPU →";
                    _btnWizardStep1Primary.Location = new Point(372, 514);
                    _btnWizardStep1Primary.Size = new Size(336, 48);
                }
                else if (needsBios)
                {
                    _btnWizardStep1Primary.Text = "Show Me How to Fix in BIOS →";
                    _btnWizardStep1Primary.Location = new Point(380, 514);
                    _btnWizardStep1Primary.Size = new Size(320, 48);
                }
                else if (hasExisting)
                {
                    _btnWizardStep1Primary.Text = "Next: Deepen or Start Fresh →";
                    _btnWizardStep1Primary.Location = new Point(380, 514);
                    _btnWizardStep1Primary.Size = new Size(320, 48);
                }
                else
                {
                    _btnWizardStep1Primary.Text = "Pick Your Undervolt →";
                    _btnWizardStep1Primary.Location = new Point(390, 514);
                    _btnWizardStep1Primary.Size = new Size(300, 48);
                }
            }
            if (_btnWizardStep2Verify != null)
            {
                _btnWizardStep2Verify.Visible = needsBios;
            }
            if (_btnWizardStep2Next != null)
            {
                if (needsBios)
                {
                    _btnWizardStep2Next.Text = "Skip BIOS Setup...";
                    _btnWizardStep2Next.IsPrimary = false;
                    _btnWizardStep2Next.IsMutedGated = true;
                }
                else
                {
                    _btnWizardStep2Next.Text = hasExisting ? "Next: Deepen or Start Fresh →" : "Pick Your Undervolt →";
                    _btnWizardStep2Next.IsPrimary = true;
                    _btnWizardStep2Next.IsMutedGated = false;
                }
            }

            bool isSampleSnap = _snapshot.State != null && _snapshot.State.IsSampleShowcase;
            bool useLanQr = isSampleSnap || StateService.IsLocalPortOpenCached(8484, 50);
            string payload;
            if (useLanQr)
            {
                string lanIp = isSampleSnap ? "192.168.1.66" : StateService.ResolveLocalLanIPv4();
                string lanBase = StateService.BuildLanDashboardUrl(lanIp, 8484);
                payload = HardwareAdvisor.BuildBiosPocketQrPayload(_snapshot, rep, lanBase);
            }
            else
            {
                payload = HardwareAdvisor.BuildAnywhereBiosSetupQrUrl(rep);
            }
            if (!string.Equals(_currentOnboardingQrPayload, payload, StringComparison.Ordinal))
            {
                _currentOnboardingQrPayload = payload;
                if (_onboardingQrDisplay != null) _onboardingQrDisplay.SetPayload(payload);
            }
            bool isUrl = !string.IsNullOrEmpty(payload) && payload.StartsWith("http", StringComparison.OrdinalIgnoreCase);
            if (_lblOnboardingQrUrl != null)
            {
                _lblOnboardingQrUrl.Text = isUrl ? payload : "Offline BIOS Steps QR";
            }
            if (_btnOnboardingCopyQr != null)
            {
                _btnOnboardingCopyQr.Text = isUrl ? "Copy Phone Link" : "Copy Steps";
                _btnOnboardingCopyQr.Enabled = !string.IsNullOrEmpty(payload);
            }

            if (_wizardStep1Panel != null) _wizardStep1Panel.Invalidate();
            if (_wizardStep2Panel != null) _wizardStep2Panel.Invalidate();
            if (_wizardStep3Panel != null) _wizardStep3Panel.Invalidate();
            UpdateOnboardingPresetSelection();
        }

        private void CopyOnboardingQrPayload()
        {
            if (!string.IsNullOrEmpty(_currentOnboardingQrPayload))
            {
                CopyToClipboardSafe(_currentOnboardingQrPayload);
                if (_btnOnboardingCopyQr != null)
                {
                    _btnOnboardingCopyQr.ShowTransientFeedback("✓ Copied!", DarkTheme.AccentGreen, 1500);
                }
            }
        }

        private void DismissOnboardingPreference()
        {
            if (_uiPrefs == null) _uiPrefs = new UiPreferences();
            _uiPrefs.OnboardingDismissed = true;
            if (_snapshot != null && _snapshot.LiveCpu != null)
            {
                string liveKey = StateService.ComputeCpuOnboardingKey(_snapshot.LiveCpu);
                if (!string.IsNullOrEmpty(liveKey))
                {
                    _uiPrefs.OnboardingDismissedCpuKey = liveKey;
                }
            }
            string prefDir = (_snapshot != null && !string.IsNullOrEmpty(_snapshot.StateDir))
                ? _snapshot.StateDir
                : _stateDirOverride;
            if (!string.IsNullOrEmpty(prefDir) && (_snapshot == null || _snapshot.State == null || !_snapshot.State.IsSampleShowcase))
            {
                try
                {
                    _uiPrefs = StateService.SaveUiPreferences(prefDir, _uiPrefs);
                    NotifyUiPreferencesChanged();
                }
                catch
                {
                }
            }
        }

        private void BuildTab0()
        {
            // 4 Hero Metric Cards (y = 0..84)
            _heroCoAvg = CreateHeroCard(0, 0, 249, 84, "CURVE OFFSET", DarkTheme.AccentCyan);
            _heroStartup = CreateHeroCard(263, 0, 249, 84, "STARTUP AUTO-APPLY", DarkTheme.AccentGreen);
            _heroThermal = CreateHeroCard(526, 0, 249, 84, "POWER & TEMPS", DarkTheme.AccentPurple);
            _heroProfile = CreateHeroCard(789, 0, 251, 84, "STABILITY", DarkTheme.AccentAmber);

            _tab0Panel.Controls.Add(_heroCoAvg);
            _tab0Panel.Controls.Add(_heroStartup);
            _tab0Panel.Controls.Add(_heroThermal);
            _tab0Panel.Controls.Add(_heroProfile);

            // Safety Margin Dial Card (y = 96..166)
            _dialCard = new DoubleBufferedPanel();
            _dialCard.Location = new Point(0, 96);
            _dialCard.Size = new Size(1040, 70);
            _dialCard.Paint += PaintDialCard;
            _tab0Panel.Controls.Add(_dialCard);

            int[] dialVals = new int[] { 0, 1, 2, 3, 5 };
            string[] dialLabels = new string[] { "+0 Exact", "+1", "+2 Safer", "+3", "+5" };
            int[] dialWidths = new int[] { 88, 60, 90, 60, 60 };
            _dialButtons = new PillButton[dialVals.Length];

            int dx = 370;
            for (int i = 0; i < dialVals.Length; i++)
            {
                int val = dialVals[i];
                PillButton btn = new PillButton();
                btn.Text = dialLabels[i];
                btn.Font = _btnFont;
                btn.AccentColor = DarkTheme.AccentCyan;
                btn.Location = new Point(dx, 17);
                btn.Size = new Size(dialWidths[i], 36);
                btn.Click += delegate
                {
                    _previewStockZero = false;
                    _hasCustomActionStatus = false;
                    _pendingSafetyAddCo = val;
                    UpdateCurvePreviewUi();
                };
                _dialButtons[i] = btn;
                _dialCard.Controls.Add(btn);
                dx += dialWidths[i] + 8;
            }

            _btnDialStock = new PillButton();
            _btnDialStock.Text = "Stock 0 (Pause)";
            _btnDialStock.Font = _btnFont;
            _btnDialStock.AccentColor = DarkTheme.AccentAmber;
            _btnDialStock.Location = new Point(dx + 4, 17);
            _btnDialStock.Size = new Size(134, 36);
            _btnDialStock.Click += delegate
            {
                _previewStockZero = true;
                _hasCustomActionStatus = false;
                UpdateCurvePreviewUi();
            };
            _dialCard.Controls.Add(_btnDialStock);
            dx += 146;

            _btnResetNudges = new PillButton();
            _btnResetNudges.Text = "Reset Nudges";
            _btnResetNudges.Font = _smallFont;
            _btnResetNudges.AccentColor = DarkTheme.TextSecondary;
            _btnResetNudges.Location = new Point(dx + 2, 17);
            _btnResetNudges.Size = new Size(108, 36);
            _btnResetNudges.Click += delegate
            {
                _previewStockZero = false;
                _hasCustomActionStatus = false;
                _pendingCoreAdjust.Clear();
                if (_snapshot != null && _snapshot.State != null)
                {
                    for (int i = 0; i < _snapshot.State.Cores.Count; i++)
                    {
                        _pendingCoreAdjust[_snapshot.State.Cores[i].LogicalCore] = 0;
                    }
                }
                UpdateCurvePreviewUi();
            };
            _dialCard.Controls.Add(_btnResetNudges);

            _btnPptUnlock = new PillButton();
            _btnPptUnlock.Text = "PPT Cap → Unlock Auto";
            _btnPptUnlock.Font = _btnFont;
            _btnPptUnlock.AccentColor = DarkTheme.AccentAmber;
            _btnPptUnlock.Location = new Point(718, 17);
            _btnPptUnlock.Size = new Size(306, 36);
            _btnPptUnlock.Visible = false;
            _btnPptUnlock.Click += OnToggleThermalPptUnlockClicked;
            _dialCard.Controls.Add(_btnPptUnlock);

            // Simple Mode slim crash-helper buttons inside _dialCard
            _btnSimpleMakeSafer = new PillButton();
            _btnSimpleMakeSafer.Text = "Had a crash? Make Safer (+1)";
            _btnSimpleMakeSafer.Font = _smallFont;
            _btnSimpleMakeSafer.AccentColor = DarkTheme.AccentAmber;
            _btnSimpleMakeSafer.CornerRadius = 8;
            _btnSimpleMakeSafer.Location = new Point(788, 11);
            _btnSimpleMakeSafer.Size = new Size(236, 34);
            _btnSimpleMakeSafer.Visible = false;
            _btnSimpleMakeSafer.Click += delegate
            {
                _previewStockZero = false;
                _hasCustomActionStatus = false;
                _pendingSafetyAddCo = StateService.ClampSafetyMargin(_pendingSafetyAddCo + 1);
                UpdateCurvePreviewUi();
                _btnSimpleMakeSafer.ShowTransientFeedback(
                    string.Format(CultureInfo.InvariantCulture, "✓ Safer (+{0})", _pendingSafetyAddCo),
                    DarkTheme.AccentGreen,
                    1400);
            };
            _dialCard.Controls.Add(_btnSimpleMakeSafer);

            _btnSimpleResetSafe = new PillButton();
            _btnSimpleResetSafe.Text = "Reset";
            _btnSimpleResetSafe.Font = _smallFont;
            _btnSimpleResetSafe.AccentColor = DarkTheme.TextSecondary;
            _btnSimpleResetSafe.CornerRadius = 8;
            _btnSimpleResetSafe.Location = new Point(940, 11);
            _btnSimpleResetSafe.Size = new Size(84, 34);
            _btnSimpleResetSafe.Visible = false;
            _btnSimpleResetSafe.Click += delegate
            {
                _previewStockZero = false;
                _hasCustomActionStatus = false;
                _pendingSafetyAddCo = 0;
                _pendingCoreAdjust.Clear();
                if (_snapshot != null && _snapshot.State != null)
                {
                    for (int i = 0; i < _snapshot.State.Cores.Count; i++)
                    {
                        _pendingCoreAdjust[_snapshot.State.Cores[i].LogicalCore] = 0;
                    }
                }
                UpdateCurvePreviewUi();
            };
            _dialCard.Controls.Add(_btnSimpleResetSafe);

            // Fresh Install Quick-Restore Banner (y = 96..166, shown when HasState == false)
            _freshRestoreBanner = new DoubleBufferedPanel();
            _freshRestoreBanner.Location = new Point(0, 96);
            _freshRestoreBanner.Size = new Size(1040, 70);
            _freshRestoreBanner.Visible = false;
            _freshRestoreBanner.Paint += PaintFreshRestoreBanner;
            _tab0Panel.Controls.Add(_freshRestoreBanner);

            _lblFreshTitle = new Label();
            _lblFreshTitle.UseMnemonic = false;
            _lblFreshTitle.Text = "Fresh Install Detected — Restore Your Previous AM5 Tune?";
            _lblFreshTitle.Font = _sectionTitleFont;
            _lblFreshTitle.ForeColor = DarkTheme.TextPrimary;
            _lblFreshTitle.BackColor = Color.Transparent;
            _lblFreshTitle.Location = new Point(16, 11);
            _lblFreshTitle.Size = new Size(624, 24);
            _freshRestoreBanner.Controls.Add(_lblFreshTitle);

            _lblFreshSub = new Label();
            _lblFreshSub.UseMnemonic = false;
            _lblFreshSub.AutoEllipsis = true;
            _lblFreshSub.Text = "Check your anonymous Cloud Backup (Motherboard + CPU) or import a portable Undervolty folder.";
            _lblFreshSub.Font = _smallFont;
            _lblFreshSub.ForeColor = DarkTheme.TextSecondary;
            _lblFreshSub.BackColor = Color.Transparent;
            _lblFreshSub.Location = new Point(16, 36);
            _lblFreshSub.Size = new Size(624, 22);
            _freshRestoreBanner.Controls.Add(_lblFreshSub);

            // Aborted Run Safety Banner (y = 96..166, shown instead of Safety Margin Dial when status is ABORTED_*)
            _abortedBanner = new DoubleBufferedPanel();
            _abortedBanner.Location = new Point(0, 96);
            _abortedBanner.Size = new Size(1040, 70);
            _abortedBanner.Visible = false;
            _abortedBanner.Paint += PaintAbortedBanner;
            _tab0Panel.Controls.Add(_abortedBanner);

            _lblAbortedTitle = new Label();
            _lblAbortedTitle.UseMnemonic = false;
            _lblAbortedTitle.Text = "Run Aborted — Silicon Safely Held at Stock CO = 0";
            _lblAbortedTitle.Font = _sectionTitleFont;
            _lblAbortedTitle.ForeColor = DarkTheme.AccentRed;
            _lblAbortedTitle.BackColor = Color.Transparent;
            _lblAbortedTitle.Location = new Point(16, 11);
            _lblAbortedTitle.Size = new Size(680, 24);
            _abortedBanner.Controls.Add(_lblAbortedTitle);

            _lblAbortedSub = new Label();
            _lblAbortedSub.UseMnemonic = false;
            _lblAbortedSub.AutoEllipsis = true;
            _lblAbortedSub.Text = "No verified Curve Optimizer offsets were saved. Adjust BIOS/eCLK or load a saved profile.";
            _lblAbortedSub.Font = _smallFont;
            _lblAbortedSub.ForeColor = DarkTheme.TextPrimary;
            _lblAbortedSub.BackColor = Color.Transparent;
            _lblAbortedSub.Location = new Point(16, 36);
            _lblAbortedSub.Size = new Size(680, 22);
            _abortedBanner.Controls.Add(_lblAbortedSub);

            _btnAbortedOpenVault = new PillButton();
            _btnAbortedOpenVault.Text = "Load Saved Profile";
            _btnAbortedOpenVault.Font = _btnFont;
            _btnAbortedOpenVault.AccentColor = DarkTheme.AccentCyan;
            _btnAbortedOpenVault.Location = new Point(712, 17);
            _btnAbortedOpenVault.Size = new Size(160, 36);
            _btnAbortedOpenVault.Click += delegate { SelectTab(2); };
            _abortedBanner.Controls.Add(_btnAbortedOpenVault);

            _btnAbortedOpenTune = new PillButton();
            _btnAbortedOpenTune.Text = "Tune & Fix";
            _btnAbortedOpenTune.Font = _btnFont;
            _btnAbortedOpenTune.AccentColor = DarkTheme.AccentAmber;
            _btnAbortedOpenTune.Location = new Point(882, 17);
            _btnAbortedOpenTune.Size = new Size(140, 36);
            _btnAbortedOpenTune.Click += delegate { SelectTab(1); };
            _abortedBanner.Controls.Add(_btnAbortedOpenTune);

            _btnFreshCheckCloud = new PillButton();
            _btnFreshCheckCloud.Text = "Check Cloud Backup";
            _btnFreshCheckCloud.Font = _btnFont;
            _btnFreshCheckCloud.IsPrimary = true;
            _btnFreshCheckCloud.AccentColor = DarkTheme.AccentCyan;
            _btnFreshCheckCloud.Location = new Point(652, 17);
            _btnFreshCheckCloud.Size = new Size(184, 36);
            _btnFreshCheckCloud.Click += delegate
            {
                if (_freshBannerOpensUpgradeWizard)
                {
                    ShowGuidedSetup();
                    return;
                }
                SelectTab(2);
                TriggerCloudLookupAsync();
            };
            _freshRestoreBanner.Controls.Add(_btnFreshCheckCloud);

            _btnFreshImport = new PillButton();
            _btnFreshImport.Text = "Import Portable Tune...";
            _btnFreshImport.Font = _btnFont;
            _btnFreshImport.AccentColor = DarkTheme.AccentGreen;
            _btnFreshImport.Location = new Point(844, 17);
            _btnFreshImport.Size = new Size(180, 36);
            _btnFreshImport.Click += delegate(object s, EventArgs ev)
            {
                if (_freshBannerOpensUpgradeWizard)
                {
                    SelectTab(2);
                    TriggerCloudLookupAsync();
                    return;
                }
                OnImportProfileClicked(s, ev);
            };
            _freshRestoreBanner.Controls.Add(_btnFreshImport);

            // Per-Core Curve Matrix (y = 178..518)
            _coreMatrix = new CoreMatrixControl();
            _coreMatrix.Location = new Point(0, 178);
            _coreMatrix.Size = new Size(1040, 340);
            _coreMatrix.CoreNudged += OnCoreNudged;
            _tab0Panel.Controls.Add(_coreMatrix);

            // Footer Action Bar (y = 532..574)
            _btnApplyCurve = new PillButton();
            _btnApplyCurve.Text = "Apply Undervolt";
            _btnApplyCurve.Font = _btnFont;
            _btnApplyCurve.IsPrimary = true;
            _btnApplyCurve.AccentColor = DarkTheme.AccentCyan;
            _btnApplyCurve.Location = new Point(0, 532);
            _btnApplyCurve.Size = new Size(196, 42);
            _btnApplyCurve.Click += OnApplyCurveClicked;
            _tab0Panel.Controls.Add(_btnApplyCurve);

            _btnToggleStartup = new PillButton();
            _btnToggleStartup.ShowToggleSwitch = true;
            _btnToggleStartup.Text = "Apply on Startup";
            _btnToggleStartup.Font = _btnFont;
            _btnToggleStartup.AccentColor = DarkTheme.AccentCyan;
            _btnToggleStartup.Location = new Point(204, 532);
            _btnToggleStartup.Size = new Size(204, 42);
            _btnToggleStartup.Click += delegate { ToggleStartupAutoApply(); };
            _tab0Panel.Controls.Add(_btnToggleStartup);

            _btnQuickSaveProfile = new PillButton();
            _btnQuickSaveProfile.Text = "Save Profile";
            _btnQuickSaveProfile.Font = _btnFont;
            _btnQuickSaveProfile.AccentColor = DarkTheme.AccentPurple;
            _btnQuickSaveProfile.Location = new Point(416, 532);
            _btnQuickSaveProfile.Size = new Size(124, 42);
            _btnQuickSaveProfile.Click += OnSaveCurrentProfileClicked;
            _tab0Panel.Controls.Add(_btnQuickSaveProfile);

            _btnResetWindows = new PillButton();
            _btnResetWindows.Text = "Reset to Stock...";
            _btnResetWindows.Font = _btnFont;
            _btnResetWindows.AccentColor = DarkTheme.AccentAmber;
            _btnResetWindows.Location = new Point(548, 532);
            _btnResetWindows.Size = new Size(148, 42);
            _btnResetWindows.Click += delegate { PromptAndResetWindowsDefaults(); };
            _tab0Panel.Controls.Add(_btnResetWindows);

            _btnReviewCrash = new PillButton();
            _btnReviewCrash.Text = "Resolve Crash";
            _btnReviewCrash.Font = _btnFont;
            _btnReviewCrash.IsPrimary = true;
            _btnReviewCrash.AccentColor = DarkTheme.AccentAmber;
            _btnReviewCrash.Location = new Point(704, 532);
            _btnReviewCrash.Size = new Size(198, 42);
            _btnReviewCrash.Visible = false;
            _btnReviewCrash.Click += delegate { ShowCrashDialogIfNeeded(true); };
            _tab0Panel.Controls.Add(_btnReviewCrash);

            _lblFooterStatus = new Label();
            _lblFooterStatus.UseMnemonic = false;
            _lblFooterStatus.AutoEllipsis = true;
            _lblFooterStatus.Font = _smallFont;
            _lblFooterStatus.ForeColor = DarkTheme.TextSecondary;
            _lblFooterStatus.TextAlign = ContentAlignment.MiddleRight;
            _lblFooterStatus.Location = new Point(704, 532);
            _lblFooterStatus.Size = new Size(336, 42);
            _tab0Panel.Controls.Add(_lblFooterStatus);
        }

        private void PaintFreshRestoreBanner(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle r = new Rectangle(0, 0, _freshRestoreBanner.Width - 1, _freshRestoreBanner.Height - 1);
            Color fillCol = _freshBannerOpensUpgradeWizard ? Color.FromArgb(44, 30, 14) : Color.FromArgb(16, 36, 54);
            Color borderCol = _freshBannerOpensUpgradeWizard ? Color.FromArgb(180, DarkTheme.AccentAmber) : Color.FromArgb(165, DarkTheme.AccentCyan);
            Color barCol = _freshBannerOpensUpgradeWizard ? DarkTheme.AccentAmber : DarkTheme.AccentGreen;
            using (SolidBrush bg = new SolidBrush(fillCol))
            using (Pen bd = new Pen(borderCol, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 10);
                DarkTheme.DrawRoundedRect(g, bd, r, 10);
            }
            using (SolidBrush bar = new SolidBrush(barCol))
            {
                DarkTheme.FillRoundedRect(g, bar, new Rectangle(1, 12, 4, _freshRestoreBanner.Height - 24), 2);
            }
        }

        private void PaintAbortedBanner(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle r = new Rectangle(0, 0, _abortedBanner.Width - 1, _abortedBanner.Height - 1);
            using (SolidBrush bg = new SolidBrush(Color.FromArgb(46, 18, 24)))
            using (Pen bd = new Pen(Color.FromArgb(185, DarkTheme.AccentRed), 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 10);
                DarkTheme.DrawRoundedRect(g, bd, r, 10);
            }
            using (SolidBrush bar = new SolidBrush(DarkTheme.AccentRed))
            {
                DarkTheme.FillRoundedRect(g, bar, new Rectangle(1, 12, 4, _abortedBanner.Height - 24), 2);
            }
        }

        private HeroMetricCard CreateHeroCard(int x, int y, int w, int h, string label, Color accent)
        {
            HeroMetricCard c = new HeroMetricCard();
            c.Location = new Point(x, y);
            c.Size = new Size(w, h);
            c.LabelText = label;
            c.AccentColor = accent;
            return c;
        }

        private void PaintDialCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle r = new Rectangle(0, 0, _dialCard.Width - 1, _dialCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 10);
                DarkTheme.DrawRoundedRect(g, bp, r, 10);
            }

            if (!IsExpertMode())
            {
                TextRenderer.DrawText(
                    g,
                    "Everything stable?",
                    _sectionTitleFont,
                    new Rectangle(18, 0, 152, _dialCard.Height),
                    DarkTheme.TextPrimary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                string simpleHint;
                Color hintCol;
                if (_previewStockZero)
                {
                    simpleHint = "Previewing stock CO = 0 — click Apply below to pause.";
                    hintCol = DarkTheme.AccentAmber;
                }
                else if (_pendingSafetyAddCo > 0)
                {
                    simpleHint = string.Format(CultureInfo.InvariantCulture, "Shifted +{0} safer — click Apply below to save.", _pendingSafetyAddCo);
                    hintCol = DarkTheme.AccentCyan;
                }
                else
                {
                    simpleHint = "If a game or app ever crashes, tap Make Safer.";
                    hintCol = DarkTheme.TextSecondary;
                }

                int maxRight = (_btnSimpleMakeSafer != null && _btnSimpleMakeSafer.Visible) ? (_btnSimpleMakeSafer.Left - 14) : (_dialCard.Width - 20);
                TextRenderer.DrawText(
                    g,
                    simpleHint,
                    _bodyFont,
                    new Rectangle(174, 0, Math.Max(160, maxRight - 174), _dialCard.Height),
                    hintCol,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                return;
            }

            bool compactLeft = (_btnPptUnlock != null && _btnPptUnlock.Visible);
            int leftW = compactLeft ? 222 : 342;
            string sub = compactLeft
                ? "Shift all cores safer"
                : "Shift all cores safer without re-tuning";
            TextRenderer.DrawText(g, "Safety Margin", _sectionTitleFont, new Rectangle(16, 12, leftW, 22), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, sub, _smallFont, new Rectangle(16, 36, leftW, 20), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        private bool ShouldShowTab1BannerInSimpleMode()
        {
            if (_snapshot == null) return false;
            // In Simple Running Live mode, status & cooldown are shown directly inside the calm Live Progress card
            if (_snapshot.IsRunActive) return false;
            if (!string.IsNullOrEmpty(_tab1TransientBannerText)) return true;
            if (_snapshot.State != null && _snapshot.State.HasState && _snapshot.CpuMatch != null && !_snapshot.CpuMatch.Matches) return true;
            if (_snapshot.HealthState == TrayHealthState.Aborted) return true;
            if (IsInterruptedResumableState()) return true;
            if (_snapshot.AdvisorReport != null && _snapshot.AdvisorReport.NeedsAnyBiosChange) return true;
            return false;
        }

        private static bool HasRamExpoBiosFixNeeded(HardwareAdvisorReport adv)
        {
            if (adv == null || adv.OnboardingSteps == null) return false;
            for (int i = 0; i < adv.OnboardingSteps.Count; i++)
            {
                OnboardingChecklistStep st = adv.OnboardingSteps[i];
                if (st != null && string.Equals(st.Id, HardwareAdvisor.StepIdRamExpo, StringComparison.OrdinalIgnoreCase))
                {
                    return st.NeedsBiosChange;
                }
            }
            return false;
        }

        private static bool HasWarningUnlock(HardwareAdvisorReport adv)
        {
            if (adv == null || adv.Unlocks == null) return false;
            for (int i = 0; i < adv.Unlocks.Count; i++)
            {
                AdvisorUnlockItem u = adv.Unlocks[i];
                if (u != null && string.Equals(u.Status, AdvisorUnlockItem.StatusWarning, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private void UpdateTab3NavButtonAttention()
        {
            if (_tabBtn3 == null) return;
            bool expert = IsExpertMode();
            HardwareAdvisorReport adv = (_snapshot != null) ? _snapshot.AdvisorReport : null;
            bool needsBios = adv != null && adv.NeedsAnyBiosChange;
            bool hasWarnUnlock = HasWarningUnlock(adv);
            bool showWarn = expert ? hasWarnUnlock : needsBios;

            if (expert)
            {
                _tabBtn3.Text = showWarn ? "BIOS & Unlocks  !" : "BIOS & Unlocks";
                _tabBtn3.Size = new Size(showWarn ? 160 : 146, 36);
            }
            else
            {
                _tabBtn3.Text = needsBios ? "BIOS Guide  !" : "BIOS Guide";
                _tabBtn3.Size = new Size(needsBios ? 132 : 118, 36);
            }

            if (!_tabBtn3.Selected && showWarn)
            {
                _tabBtn3.AccentColor = DarkTheme.AccentAmber;
                _tabBtn3.ForeColor = DarkTheme.AccentAmber;
            }
            else
            {
                _tabBtn3.AccentColor = DarkTheme.AccentCyan;
                _tabBtn3.ForeColor = DarkTheme.TextPrimary;
            }
        }

        private void ApplyExperienceModeToUi()
        {
            bool expert = IsExpertMode();
            if (_experienceToggle != null)
            {
                _experienceToggle.IsExpert = expert;
            }
            if (_coreMatrix != null)
            {
                _coreMatrix.SimpleMode = !expert;
            }

            // Tab Bar & Sub-nav chrome (Tab 3 renamed BIOS Guide in Simple, BIOS & Unlocks in Expert)
            UpdateTab3NavButtonAttention();
            if (!_isGuidedSetupVisible)
            {
                if (_lblNavContext != null) _lblNavContext.Visible = expert;
                if (_btnQuickWeb != null) _btnQuickWeb.Visible = expert;
            }

            // Tab 0 (My Curve): 3 spacious Hero Cards + slim crash helper in Simple vs 4 Hero Cards + 8-button dial in Expert
            if (_heroCoAvg != null && _heroStartup != null && _heroThermal != null && _heroProfile != null)
            {
                if (expert)
                {
                    _heroCoAvg.LabelText = "CURVE OFFSET";
                    _heroCoAvg.Location = new Point(0, 0);
                    _heroCoAvg.Size = new Size(249, 84);
                    _heroStartup.LabelText = "STARTUP AUTO-APPLY";
                    _heroStartup.Location = new Point(263, 0);
                    _heroStartup.Size = new Size(249, 84);
                    _heroThermal.LabelText = "POWER & TEMPS";
                    _heroThermal.Location = new Point(526, 0);
                    _heroThermal.Size = new Size(249, 84);
                    _heroThermal.Visible = true;
                    _heroProfile.LabelText = "STABILITY";
                    _heroProfile.Location = new Point(789, 0);
                    _heroProfile.Size = new Size(251, 84);
                }
                else
                {
                    _heroCoAvg.LabelText = "YOUR UNDERVOLT";
                    _heroCoAvg.Location = new Point(0, 0);
                    _heroCoAvg.Size = new Size(337, 86);
                    _heroStartup.LabelText = "WINDOWS STARTUP";
                    _heroStartup.Location = new Point(351, 0);
                    _heroStartup.Size = new Size(337, 86);
                    _heroThermal.Visible = false;
                    _heroProfile.LabelText = "TESTED DEPTH";
                    _heroProfile.Location = new Point(702, 0);
                    _heroProfile.Size = new Size(338, 86);
                }
                _heroCoAvg.Invalidate();
                _heroStartup.Invalidate();
                _heroThermal.Invalidate();
                _heroProfile.Invalidate();
            }

            if (_dialCard != null)
            {
                _dialCard.Location = new Point(0, expert ? 96 : 98);
                _dialCard.Size = new Size(1040, expert ? 70 : 56);
                if (_dialButtons != null)
                {
                    for (int i = 0; i < _dialButtons.Length; i++)
                    {
                        if (_dialButtons[i] != null) _dialButtons[i].Visible = expert;
                    }
                }
                if (_btnDialStock != null) _btnDialStock.Visible = expert;
                if (_btnResetNudges != null) _btnResetNudges.Visible = expert;
                if (!expert && _btnPptUnlock != null) _btnPptUnlock.Visible = false;
                if (_btnSimpleMakeSafer != null) _btnSimpleMakeSafer.Visible = !expert;
                if (expert && _btnSimpleResetSafe != null) _btnSimpleResetSafe.Visible = false;
                _dialCard.Invalidate();
            }
            if (_freshRestoreBanner != null)
            {
                _freshRestoreBanner.Location = new Point(0, expert ? 96 : 98);
                _freshRestoreBanner.Size = new Size(1040, expert ? 70 : 58);
                if (_lblFreshTitle != null) _lblFreshTitle.Location = new Point(16, expert ? 11 : 7);
                if (_lblFreshSub != null) _lblFreshSub.Location = new Point(16, expert ? 36 : 31);
                if (_btnFreshCheckCloud != null) _btnFreshCheckCloud.Location = new Point(652, expert ? 17 : 11);
                if (_btnFreshImport != null) _btnFreshImport.Location = new Point(844, expert ? 17 : 11);
            }
            if (_abortedBanner != null)
            {
                _abortedBanner.Location = new Point(0, expert ? 96 : 98);
                _abortedBanner.Size = new Size(1040, expert ? 70 : 58);
                if (_lblAbortedTitle != null) _lblAbortedTitle.Location = new Point(16, expert ? 11 : 7);
                if (_lblAbortedSub != null) _lblAbortedSub.Location = new Point(16, expert ? 36 : 31);
                if (_btnAbortedOpenVault != null) _btnAbortedOpenVault.Location = new Point(712, expert ? 17 : 11);
                if (_btnAbortedOpenTune != null) _btnAbortedOpenTune.Location = new Point(882, expert ? 17 : 11);
            }
            if (_coreMatrix != null)
            {
                _coreMatrix.Location = new Point(0, expert ? 178 : 166);
                _coreMatrix.Size = new Size(1040, expert ? 340 : 352);
            }
            if (_tab0Panel != null)
            {
                _tab0Panel.Invalidate(true);
            }

            // Tab 1 (Tune): Calm Simple Mode (Idle 4-card picker + CTA + Phone QR; Running Live dedicated focus) vs Full Expert Mode
            ApplyTab1ExperienceLayout(expert);

            // Tab 2 (Profiles): Clean Saved-Tune Cards + Slim 1-Row Auto Cloud Backup Bar in Simple vs Full 8-Col Vault & Cloud Panel in Expert
            ApplyTab2ExperienceLayout(expert);

            // Tab 3 (BIOS Guide in Simple vs BIOS & Unlocks in Expert)
            ApplyTab3ExperienceLayout(expert);
        }

        private void ApplyTab1ExperienceLayout(bool expert)
        {
            bool isRunActive = _snapshot != null && _snapshot.IsRunActive;

            if (expert)
            {
                if (_tuneBannerPanel != null)
                {
                    _tuneBannerPanel.Location = new Point(0, 0);
                    _tuneBannerPanel.Size = new Size(1040, 50);
                    _tuneBannerPanel.Visible = true;
                }
                if (_simpleTuneHeaderPanel != null) _simpleTuneHeaderPanel.Visible = false;
                if (_simpleTuneCtaCard != null) _simpleTuneCtaCard.Visible = false;
                if (_btnSimpleStopRun != null) _btnSimpleStopRun.Visible = false;

                if (_speedCards != null && _speedCards.Length == 4)
                {
                    _speedCards[0].DisplayTitle = "Express";
                    _speedCards[0].BufferText = "+2 CO Safety Buffer";
                    _speedCards[0].DescriptionText = "Fast per-core discovery & PBO tune.";
                    _speedCards[1].DisplayTitle = "Standard";
                    _speedCards[1].BufferText = "+2 CO Safety Buffer";
                    _speedCards[1].DescriptionText = "Daily-driver 5-stage per-core validation.";
                    _speedCards[2].DisplayTitle = "Overnight";
                    _speedCards[2].BufferText = "+1 CO Enthusiast";
                    _speedCards[2].DescriptionText = "Deep multi-workload run with 3h soak.";
                    _speedCards[3].DisplayTitle = "FullWeek";
                    _speedCards[3].BufferText = "+1 CO Maximum";
                    _speedCards[3].DescriptionText = "Enthusiast 42h thermal & idle soak.";
                    UpdateSpeedCardDurationEstimates(false);

                    for (int i = 0; i < 4; i++)
                    {
                        _speedCards[i].SimpleMode = false;
                        _speedCards[i].IsCompletedLocked = false;
                        _speedCards[i].IsCurrentActiveTier = false;
                        _speedCards[i].Visible = true;
                        _speedCards[i].Location = new Point(i * 263, 58);
                        _speedCards[i].Size = new Size(i == 3 ? 251 : 249, 152);
                        _speedCards[i].Invalidate();
                    }
                }

                if (_siliconVfCard != null)
                {
                    _siliconVfCard.Visible = true;
                    _siliconVfCard.Location = new Point(0, 218);
                    _siliconVfCard.Size = new Size(1040, 78);
                    if (_btnVfBclkMinus != null) _btnVfBclkMinus.Visible = true;
                    if (_btnVfBclkLive != null) _btnVfBclkLive.Visible = true;
                    if (_btnVfBclkPlus != null) _btnVfBclkPlus.Visible = true;
                    if (_btnVfSweetSpot != null) _btnVfSweetSpot.Visible = true;
                    if (_btnSmartSeedToggle != null) _btnSmartSeedToggle.Visible = true;
                    _siliconVfCard.Invalidate();
                }

                if (_tuneOptionsCard != null)
                {
                    _tuneOptionsCard.Visible = true;
                    _tuneOptionsCard.Location = new Point(0, 304);
                    _tuneOptionsCard.Size = new Size(1040, 64);
                    if (_btnRunAbBench != null) _btnRunAbBench.Visible = true;
                    if (_btnModeDeepen != null)
                    {
                        _btnModeDeepen.Visible = true;
                        _btnModeDeepen.Location = new Point(16, 13);
                        _btnModeDeepen.Size = new Size(204, 38);
                    }
                    if (_btnModeFresh != null)
                    {
                        _btnModeFresh.Visible = true;
                        _btnModeFresh.Location = new Point(228, 13);
                        _btnModeFresh.Size = new Size(150, 38);
                    }
                    if (_btnRunAbBench != null)
                    {
                        _btnRunAbBench.Location = new Point(386, 13);
                        _btnRunAbBench.Size = new Size(154, 38);
                    }
                    if (_btnLaunchTune != null)
                    {
                        _btnLaunchTune.Location = new Point(550, 12);
                        _btnLaunchTune.Size = new Size(180, 40);
                    }
                    if (_btnStopRun != null)
                    {
                        _btnStopRun.Text = "Stop Active Run";
                        _btnStopRun.Location = new Point(738, 12);
                        _btnStopRun.Size = new Size(138, 40);
                    }
                    if (_btnOpenWebCharts != null)
                    {
                        _btnOpenWebCharts.Location = new Point(884, 12);
                        _btnOpenWebCharts.Size = new Size(140, 40);
                    }
                }

                if (_liveProgressCard != null)
                {
                    _liveProgressCard.Visible = true;
                    _liveProgressCard.Location = new Point(0, 378);
                    _liveProgressCard.Size = new Size(766, 198);
                    if (_eventsListBox != null)
                    {
                        _eventsListBox.Visible = true;
                        _eventsListBox.Location = new Point(16, 72);
                        _eventsListBox.Size = new Size(734, 114);
                    }
                    _liveProgressCard.Invalidate();
                }

                if (_lanQrCard != null)
                {
                    _lanQrCard.Visible = true;
                    _lanQrCard.Location = new Point(780, 378);
                    _lanQrCard.Size = new Size(260, 198);
                    if (_lanQrDisplay != null)
                    {
                        _lanQrDisplay.Location = new Point(74, 28);
                        _lanQrDisplay.Size = new Size(112, 112);
                    }
                    if (_lblLanQrUrl != null)
                    {
                        _lblLanQrUrl.Visible = true;
                        _lblLanQrUrl.Location = new Point(8, 142);
                        _lblLanQrUrl.Size = new Size(244, 20);
                    }
                    if (_btnCopyLanQrUrl != null)
                    {
                        _btnCopyLanQrUrl.Text = "Copy Phone Link";
                        _btnCopyLanQrUrl.Location = new Point(38, 164);
                        _btnCopyLanQrUrl.Size = new Size(184, 28);
                    }
                    _lanQrCard.Invalidate();
                }
                return;
            }

            // Simple Mode: hide all Expert-only controls cleanly
            if (_siliconVfCard != null)
            {
                _siliconVfCard.Visible = false;
                _siliconVfCard.Size = new Size(0, 0);
            }
            if (_tuneOptionsCard != null) _tuneOptionsCard.Visible = false;
            if (_btnRunAbBench != null) _btnRunAbBench.Visible = false;
            if (_eventsListBox != null) _eventsListBox.Visible = false;

            if (isRunActive)
            {
                // SIMPLE MODE VIEW 2: CALM LIVE RUNNING FOCUS (Left Progress Card + Right Dedicated Phone Monitor Card)
                if (_tuneBannerPanel != null) _tuneBannerPanel.Visible = false;
                if (_simpleTuneHeaderPanel != null) _simpleTuneHeaderPanel.Visible = false;
                if (_simpleTuneCtaCard != null) _simpleTuneCtaCard.Visible = false;
                if (_speedCards != null)
                {
                    for (int i = 0; i < _speedCards.Length; i++)
                    {
                        if (_speedCards[i] != null) _speedCards[i].Visible = false;
                    }
                }

                if (_liveProgressCard != null)
                {
                    _liveProgressCard.Location = new Point(0, 18);
                    _liveProgressCard.Size = new Size(684, 466);
                    _liveProgressCard.Visible = true;
                    if (_btnSimpleStopRun != null)
                    {
                        _btnSimpleStopRun.Visible = true;
                        _btnSimpleStopRun.Location = new Point(26, 398);
                        _btnSimpleStopRun.Size = new Size(274, 42);
                    }
                    _liveProgressCard.Invalidate();
                }

                if (_lanQrCard != null)
                {
                    _lanQrCard.Location = new Point(700, 18);
                    _lanQrCard.Size = new Size(340, 466);
                    _lanQrCard.Visible = true;
                    if (_lanQrDisplay != null)
                    {
                        _lanQrDisplay.Location = new Point(58, 102);
                        _lanQrDisplay.Size = new Size(224, 224);
                    }
                    if (_lblLanQrUrl != null)
                    {
                        _lblLanQrUrl.Visible = true;
                        _lblLanQrUrl.Location = new Point(16, 344);
                        _lblLanQrUrl.Size = new Size(308, 22);
                    }
                    if (_btnCopyLanQrUrl != null)
                    {
                        _btnCopyLanQrUrl.Text = "Copy Phone Link";
                        _btnCopyLanQrUrl.Location = new Point(28, 384);
                        _btnCopyLanQrUrl.Size = new Size(284, 42);
                    }
                    _lanQrCard.Invalidate();
                }
                return;
            }

            // SIMPLE MODE VIEW 1: CALM IDLE / EXISTING-TUNE PICKER (Header Pill + 4 Clean Cards + CTA & Phone QR Row)
            bool showBanner = ShouldShowTab1BannerInSimpleMode();
            if (_tuneBannerPanel != null)
            {
                _tuneBannerPanel.Location = new Point(0, 0);
                _tuneBannerPanel.Size = new Size(1040, 48);
                _tuneBannerPanel.Visible = showBanner;
            }
            if (_liveProgressCard != null) _liveProgressCard.Visible = false;
            if (_btnSimpleStopRun != null) _btnSimpleStopRun.Visible = false;

            int headerY = showBanner ? 58 : 4;
            if (_simpleTuneHeaderPanel != null)
            {
                _simpleTuneHeaderPanel.Location = new Point(0, headerY);
                _simpleTuneHeaderPanel.Size = new Size(1040, 44);
                _simpleTuneHeaderPanel.Visible = true;
                if (_btnSimpleModeDeepen != null)
                {
                    _btnSimpleModeDeepen.Location = new Point(686, 4);
                    _btnSimpleModeDeepen.Size = new Size(204, 36);
                }
                if (_btnSimpleModeFresh != null)
                {
                    _btnSimpleModeFresh.Location = new Point(896, 4);
                    _btnSimpleModeFresh.Size = new Size(138, 36);
                }
                _simpleTuneHeaderPanel.Invalidate();
            }

            int cardsTop = headerY + 54;
            int cardH = showBanner ? 216 : 244;
            if (_speedCards != null && _speedCards.Length == 4)
            {
                _speedCards[0].DisplayTitle = "Quick";
                _speedCards[0].BufferText = string.Empty;
                _speedCards[0].DescriptionText = "Fast safe boost";
                _speedCards[1].DisplayTitle = "Standard";
                _speedCards[1].BufferText = string.Empty;
                _speedCards[1].DescriptionText = "Best for daily gaming";
                _speedCards[2].DisplayTitle = "Overnight";
                _speedCards[2].BufferText = string.Empty;
                _speedCards[2].DescriptionText = "Deep tune while you sleep";
                _speedCards[3].DisplayTitle = "Full Week";
                _speedCards[3].BufferText = string.Empty;
                _speedCards[3].DescriptionText = "Maximum marathon test";
                UpdateSpeedCardDurationEstimates(true);

                for (int i = 0; i < 4; i++)
                {
                    _speedCards[i].SimpleMode = true;
                    _speedCards[i].Visible = true;
                    _speedCards[i].Location = new Point(i * 263, cardsTop);
                    _speedCards[i].Size = new Size(i == 3 ? 251 : 249, cardH);
                    _speedCards[i].Invalidate();
                }
            }

            int bottomRowY = cardsTop + cardH + 18;
            int bottomRowH = 160;
            if (_simpleTuneCtaCard != null)
            {
                _simpleTuneCtaCard.Location = new Point(0, bottomRowY);
                _simpleTuneCtaCard.Size = new Size(684, bottomRowH);
                _simpleTuneCtaCard.Visible = true;
                if (_btnSimpleLaunchTune != null)
                {
                    _btnSimpleLaunchTune.Location = new Point(432, 56);
                    _btnSimpleLaunchTune.Size = new Size(230, 48);
                }
                _simpleTuneCtaCard.Invalidate();
            }

            if (_lanQrCard != null)
            {
                _lanQrCard.Location = new Point(700, bottomRowY);
                _lanQrCard.Size = new Size(340, bottomRowH);
                _lanQrCard.Visible = true;
                if (_lanQrDisplay != null)
                {
                    _lanQrDisplay.Location = new Point(18, 22);
                    _lanQrDisplay.Size = new Size(116, 116);
                }
                if (_lblLanQrUrl != null) _lblLanQrUrl.Visible = false;
                if (_btnCopyLanQrUrl != null)
                {
                    _btnCopyLanQrUrl.Text = "Copy Phone Link";
                    _btnCopyLanQrUrl.Location = new Point(148, 108);
                    _btnCopyLanQrUrl.Size = new Size(174, 32);
                }
                _lanQrCard.Invalidate();
            }
        }

        private void ApplyTab2ExperienceLayout(bool expert)
        {
            if (_profileVaultControl != null)
            {
                _profileVaultControl.SimpleMode = !expert;
            }

            if (expert)
            {
                if (_vaultActionCard != null)
                {
                    _vaultActionCard.Location = new Point(0, 0);
                    _vaultActionCard.Size = new Size(1040, 64);
                    _vaultActionCard.Invalidate();
                }
                if (_btnVaultSaveCurrent != null)
                {
                    _btnVaultSaveCurrent.Text = "Save Current...";
                    _btnVaultSaveCurrent.Location = new Point(276, 14);
                    _btnVaultSaveCurrent.Size = new Size(120, 36);
                }
                if (_btnVaultView != null)
                {
                    _btnVaultView.Visible = true;
                    _btnVaultView.Location = new Point(402, 14);
                    _btnVaultView.Size = new Size(100, 36);
                }
                if (_btnVaultImport != null)
                {
                    _btnVaultImport.Visible = true;
                    _btnVaultImport.Text = "Import / Code...";
                    _btnVaultImport.Location = new Point(508, 14);
                    _btnVaultImport.Size = new Size(120, 36);
                }
                if (_btnVaultExport != null)
                {
                    _btnVaultExport.Visible = true;
                    _btnVaultExport.Location = new Point(634, 14);
                    _btnVaultExport.Size = new Size(126, 36);
                }
                if (_btnVaultUsb != null)
                {
                    _btnVaultUsb.Visible = true;
                    _btnVaultUsb.Text = "Create / Update USB...";
                    _btnVaultUsb.Location = new Point(766, 14);
                    _btnVaultUsb.Size = new Size(176, 36);
                }
                if (_btnVaultRefresh != null) _btnVaultRefresh.Visible = true;

                if (_profileVaultControl != null)
                {
                    _profileVaultControl.Location = new Point(0, 74);
                    _profileVaultControl.Size = new Size(1040, 320);
                    _profileVaultControl.Invalidate();
                }

                if (_cloudVaultCard != null)
                {
                    _cloudVaultCard.Location = new Point(0, 404);
                    _cloudVaultCard.Size = new Size(1040, 174);
                    _cloudVaultCard.Invalidate();
                }
                if (_btnCloudConsentToggle != null)
                {
                    _btnCloudConsentToggle.ShowToggleSwitch = false;
                    _btnCloudConsentToggle.Font = _smallFont;
                    _btnCloudConsentToggle.Location = new Point(16, 84);
                    _btnCloudConsentToggle.Size = new Size(248, 30);
                }
                if (_lblVaultStatus != null) _lblVaultStatus.Visible = true;
                if (_btnCloudCheck != null)
                {
                    _btnCloudCheck.Text = "Check / Restore Cloud Backups";
                    _btnCloudCheck.IsPrimary = true;
                    _btnCloudCheck.Location = new Point(16, 124);
                    _btnCloudCheck.Size = new Size(206, 36);
                }
                if (_btnCloudSyncAll != null) _btnCloudSyncAll.Visible = true;
                if (_btnCloudDelete != null) _btnCloudDelete.Visible = true;
                if (_cloudBackupsList != null) _cloudBackupsList.Visible = true;
            }
            else
            {
                // SIMPLE MODE: My Saved Tunes header + Spacious Saved-Tune Cards + Slim 1-Row Auto Cloud Backup Bar
                if (_vaultActionCard != null)
                {
                    _vaultActionCard.Location = new Point(0, 0);
                    _vaultActionCard.Size = new Size(1040, 58);
                    _vaultActionCard.Invalidate();
                }
                if (_btnVaultUsb != null)
                {
                    _btnVaultUsb.Visible = true;
                    _btnVaultUsb.Text = "Create / Update USB";
                    _btnVaultUsb.Location = new Point(502, 11);
                    _btnVaultUsb.Size = new Size(166, 36);
                }
                if (_btnVaultImport != null)
                {
                    _btnVaultImport.Visible = true;
                    _btnVaultImport.Text = "Import / Code...";
                    _btnVaultImport.Location = new Point(676, 11);
                    _btnVaultImport.Size = new Size(148, 36);
                }
                if (_btnVaultSaveCurrent != null)
                {
                    _btnVaultSaveCurrent.Text = "+ Save Current Tune";
                    _btnVaultSaveCurrent.Location = new Point(834, 11);
                    _btnVaultSaveCurrent.Size = new Size(190, 36);
                }
                if (_btnVaultView != null) _btnVaultView.Visible = false;
                if (_btnVaultExport != null) _btnVaultExport.Visible = false;
                if (_btnVaultRefresh != null) _btnVaultRefresh.Visible = false;

                if (_profileVaultControl != null)
                {
                    _profileVaultControl.Location = new Point(0, 68);
                    _profileVaultControl.Size = new Size(1040, 412);
                    _profileVaultControl.Invalidate();
                }

                if (_cloudVaultCard != null)
                {
                    _cloudVaultCard.Location = new Point(0, 490);
                    _cloudVaultCard.Size = new Size(1040, 86);
                    _cloudVaultCard.Invalidate();
                }
                if (_btnCloudConsentToggle != null)
                {
                    _btnCloudConsentToggle.ShowToggleSwitch = true;
                    _btnCloudConsentToggle.Font = _btnFont;
                    _btnCloudConsentToggle.Text = "Auto Backup";
                    _btnCloudConsentToggle.Location = new Point(734, 23);
                    _btnCloudConsentToggle.Size = new Size(164, 40);
                }
                if (_lblVaultStatus != null) _lblVaultStatus.Visible = false;
                if (_btnCloudCheck != null)
                {
                    _btnCloudCheck.Text = "Restore...";
                    _btnCloudCheck.IsPrimary = false;
                    _btnCloudCheck.AccentColor = DarkTheme.AccentCyan;
                    _btnCloudCheck.Location = new Point(908, 23);
                    _btnCloudCheck.Size = new Size(114, 40);
                }
                if (_btnCloudSyncAll != null) _btnCloudSyncAll.Visible = false;
                if (_btnCloudDelete != null) _btnCloudDelete.Visible = false;
                if (_cloudBackupsList != null) _cloudBackupsList.Visible = false;
            }
        }

        private void ApplyTab3ExperienceLayout(bool expert)
        {
            if (_biosBreadcrumbCard == null || _qrCard == null) return;
            _biosBreadcrumbCard.SimpleMode = !expert;

            if (expert)
            {
                // Top bar (y = 0..34)
                if (_lblTab3BottomTitle != null)
                {
                    _lblTab3BottomTitle.Text = _tab3ShowingHistory ? "Completed Tune History" : "Platform Health & BIOS";
                    _lblTab3BottomTitle.Location = new Point(2, 2);
                    _lblTab3BottomTitle.Size = new Size(208, 28);
                    _lblTab3BottomTitle.Visible = true;
                }
                if (_lblTab3BottomHw != null)
                {
                    _lblTab3BottomHw.ForeColor = DarkTheme.TextSecondary;
                    _lblTab3BottomHw.Location = new Point(214, 4);
                    _lblTab3BottomHw.Size = new Size(366, 24);
                    _lblTab3BottomHw.Visible = true;
                }
                if (_btnVerifyRamImc != null)
                {
                    _btnVerifyRamImc.Location = new Point(588, 2);
                    _btnVerifyRamImc.Size = new Size(160, 30);
                    _btnVerifyRamImc.Visible = true;
                }
                if (_btnTab3ShowUnlocks != null)
                {
                    _btnTab3ShowUnlocks.Text = "Platform & BIOS";
                    _btnTab3ShowUnlocks.Selected = !_tab3ShowingHistory;
                    _btnTab3ShowUnlocks.Location = new Point(756, 2);
                    _btnTab3ShowUnlocks.Size = new Size(148, 30);
                    _btnTab3ShowUnlocks.Visible = true;
                }
                if (_btnTab3ShowHistory != null)
                {
                    _btnTab3ShowHistory.Selected = _tab3ShowingHistory;
                    _btnTab3ShowHistory.Location = new Point(912, 2);
                    _btnTab3ShowHistory.Size = new Size(128, 30);
                    _btnTab3ShowHistory.Visible = true;
                }

                // Left Column: AM5 Hardware Check (0, 42, 648, 534)
                if (_am5UnlocksControl != null)
                {
                    _am5UnlocksControl.Location = new Point(0, 42);
                    _am5UnlocksControl.Size = new Size(648, 534);
                    _am5UnlocksControl.Visible = !_tab3ShowingHistory;
                }

                // Right Column Top: Phone BIOS Pocket QR (664, 42, 376, 220)
                _qrCard.Location = new Point(664, 42);
                _qrCard.Size = new Size(376, 220);
                _qrCard.Visible = !_tab3ShowingHistory;
                if (_lblQrTitle != null)
                {
                    _lblQrTitle.Text = "Phone BIOS Pocket QR";
                    _lblQrTitle.Font = _sectionTitleFont;
                    _lblQrTitle.Location = new Point(12, 7);
                    _lblQrTitle.Size = new Size(352, 22);
                }
                if (_lblQrSub != null) _lblQrSub.Visible = false;
                if (_qrDisplay != null)
                {
                    _qrDisplay.Location = new Point(125, 31);
                    _qrDisplay.Size = new Size(126, 126);
                }
                if (_lblQrCaption != null)
                {
                    _lblQrCaption.Location = new Point(12, 160);
                    _lblQrCaption.Size = new Size(352, 18);
                }
                if (_btnCopyQrUrl != null)
                {
                    _btnCopyQrUrl.Location = new Point(88, 183);
                    _btnCopyQrUrl.Size = new Size(200, 28);
                }

                // Right Column Bottom: UEFI BIOS Entry — Pic-7 Core-Tile Style (664, 272, 376, 304)
                _biosBreadcrumbCard.Location = new Point(664, 272);
                _biosBreadcrumbCard.Size = new Size(376, 304);
                _biosBreadcrumbCard.Visible = !_tab3ShowingHistory;
                if (_btnCopyBios != null)
                {
                    _btnCopyBios.Text = "Copy BIOS Values";
                    _btnCopyBios.Location = new Point(14, 254);
                    _btnCopyBios.Size = new Size(168, 36);
                }
                if (_btnOpenOfflineReport != null)
                {
                    _btnOpenOfflineReport.Text = "HTML Report";
                    _btnOpenOfflineReport.Location = new Point(194, 254);
                    _btnOpenOfflineReport.Size = new Size(168, 36);
                }

                // Full-width Tune History view when toggled (0, 42, 1040, 534)
                if (_historyControl != null)
                {
                    _historyControl.Location = new Point(0, 42);
                    _historyControl.Size = new Size(1040, 534);
                    _historyControl.Visible = _tab3ShowingHistory;
                }
            }
            else
            {
                // Simple Mode: Option 1 (604x576) — OR — Option 2 (376x576)
                _biosBreadcrumbCard.Location = new Point(0, 0);
                _biosBreadcrumbCard.Size = new Size(604, 576);
                _biosBreadcrumbCard.Visible = true;
                if (_btnCopyBios != null)
                {
                    _btnCopyBios.Text = "Copy Values";
                    _btnCopyBios.Location = new Point(22, 518);
                    _btnCopyBios.Size = new Size(152, 38);
                }
                if (_btnOpenOfflineReport != null)
                {
                    _btnOpenOfflineReport.Text = "Full Report";
                    _btnOpenOfflineReport.Location = new Point(186, 518);
                    _btnOpenOfflineReport.Size = new Size(146, 38);
                }

                _qrCard.Location = new Point(664, 0);
                _qrCard.Size = new Size(376, 576);
                _qrCard.Visible = true;
                if (_lblQrTitle != null)
                {
                    _lblQrTitle.Text = "Use Your Phone in BIOS";
                    _lblQrTitle.Font = _brandTitleFont;
                    _lblQrTitle.Location = new Point(20, 56);
                    _lblQrTitle.Size = new Size(336, 28);
                }
                if (_lblQrSub != null)
                {
                    _lblQrSub.Text = "Stays open while restarting so you can check off each item.";
                    _lblQrSub.Location = new Point(28, 90);
                    _lblQrSub.Size = new Size(320, 44);
                    _lblQrSub.Visible = true;
                }
                if (_qrDisplay != null)
                {
                    _qrDisplay.Location = new Point(76, 154);
                    _qrDisplay.Size = new Size(224, 224);
                }
                if (_lblQrCaption != null)
                {
                    _lblQrCaption.Location = new Point(20, 396);
                    _lblQrCaption.Size = new Size(336, 22);
                }
                if (_btnCopyQrUrl != null)
                {
                    _btnCopyQrUrl.Location = new Point(88, 436);
                    _btnCopyQrUrl.Size = new Size(200, 40);
                }

                if (_lblTab3BottomTitle != null) _lblTab3BottomTitle.Visible = false;
                if (_lblTab3BottomHw != null) _lblTab3BottomHw.Visible = false;
                if (_btnVerifyRamImc != null) _btnVerifyRamImc.Visible = false;
                if (_btnTab3ShowUnlocks != null) _btnTab3ShowUnlocks.Visible = false;
                if (_btnTab3ShowHistory != null) _btnTab3ShowHistory.Visible = false;
                if (_am5UnlocksControl != null) _am5UnlocksControl.Visible = false;
                if (_historyControl != null) _historyControl.Visible = false;
            }

            _biosBreadcrumbCard.Invalidate();
            _qrCard.Invalidate();
            if (_tab3Panel != null) _tab3Panel.Invalidate();
        }

        private void BuildTab1()
        {
            // Smart Context / CPU Mismatch Banner (y = 0..50)
            _tuneBannerPanel = new DoubleBufferedPanel();
            _tuneBannerPanel.Location = new Point(0, 0);
            _tuneBannerPanel.Size = new Size(1040, 50);
            _tuneBannerPanel.Paint += PaintTuneBanner;
            _tuneBannerPanel.Click += OnTuneBannerClicked;
            _tab1Panel.Controls.Add(_tuneBannerPanel);

            _lblTuneBanner = new Label();
            _lblTuneBanner.UseMnemonic = false;
            _lblTuneBanner.AutoEllipsis = true;
            _lblTuneBanner.Font = _bodyFont;
            _lblTuneBanner.ForeColor = DarkTheme.TextPrimary;
            _lblTuneBanner.BackColor = Color.Transparent;
            _lblTuneBanner.Location = new Point(18, 4);
            _lblTuneBanner.Size = new Size(1004, 42);
            _lblTuneBanner.TextAlign = ContentAlignment.MiddleLeft;
            _lblTuneBanner.Click += OnTuneBannerClicked;
            _tuneBannerPanel.Controls.Add(_lblTuneBanner);

            // Simple Mode Header Row (Active Tune pill on left, Deepen / Start Fresh segmented toggle on right)
            _simpleTuneHeaderPanel = new DoubleBufferedPanel();
            _simpleTuneHeaderPanel.Location = new Point(0, 4);
            _simpleTuneHeaderPanel.Size = new Size(1040, 44);
            _simpleTuneHeaderPanel.Visible = false;
            _simpleTuneHeaderPanel.Paint += PaintSimpleTuneHeaderPanel;
            _tab1Panel.Controls.Add(_simpleTuneHeaderPanel);

            _btnSimpleModeDeepen = new PillButton();
            _btnSimpleModeDeepen.Text = "Deepen Current Tune";
            _btnSimpleModeDeepen.Font = _btnFont;
            _btnSimpleModeDeepen.AccentColor = DarkTheme.AccentGreen;
            _btnSimpleModeDeepen.CornerRadius = 8;
            _btnSimpleModeDeepen.Location = new Point(686, 4);
            _btnSimpleModeDeepen.Size = new Size(204, 36);
            _btnSimpleModeDeepen.Click += delegate
            {
                SetSimpleTuneModeForTest(false);
            };
            _simpleTuneHeaderPanel.Controls.Add(_btnSimpleModeDeepen);

            _btnSimpleModeFresh = new PillButton();
            _btnSimpleModeFresh.Text = "Start Fresh";
            _btnSimpleModeFresh.Font = _btnFont;
            _btnSimpleModeFresh.AccentColor = DarkTheme.AccentCyan;
            _btnSimpleModeFresh.CornerRadius = 8;
            _btnSimpleModeFresh.Location = new Point(896, 4);
            _btnSimpleModeFresh.Size = new Size(138, 36);
            _btnSimpleModeFresh.Click += delegate
            {
                SetSimpleTuneModeForTest(true);
            };
            _simpleTuneHeaderPanel.Controls.Add(_btnSimpleModeFresh);

            // 4 Speed Profile Cards (y = 58..210 in Expert, centered Simple cards in Simple Idle)
            string[,] defs = new string[,]
            {
                { "Express",   "~25-35 min (6-8C)", "+2 CO Safety Buffer", "Fast per-core discovery & PBO tune. Ideal first pass or new CPU check." },
                { "Standard",  "~1.8-2.5 hrs",      "+2 CO Safety Buffer", "Recommended daily-driver stability with deep 5-stage per-core gauntlet." },
                { "Overnight", "~8-10 hrs",         "+1 CO Enthusiast",    "Deep multi-workload validation while you sleep with 3h soak." },
                { "FullWeek",  "~5-6 days",         "+1 CO Maximum",       "Ultimate 42h thermal & idle soak for absolute workstation stability." }
            };

            _speedCards = new SpeedProfileCard[4];
            for (int i = 0; i < 4; i++)
            {
                string key = defs[i, 0];
                SpeedProfileCard card = new SpeedProfileCard();
                card.ProfileKey = key;
                card.DurationText = defs[i, 1];
                card.BufferText = defs[i, 2];
                card.DescriptionText = defs[i, 3];
                card.Location = new Point(i * 263, 58);
                card.Size = new Size(i == 3 ? 251 : 249, 152);
                card.Click += delegate
                {
                    if (!IsExpertMode() && card.IsCompletedLocked) return;
                    SelectTuneProfile(key);
                };
                _speedCards[i] = card;
                _tab1Panel.Controls.Add(card);
            }

            // Silicon V/F Memory & BCLK2 Sweet-Spot Predictor Card (y = 218..296)
            _siliconVfCard = new DoubleBufferedPanel();
            _siliconVfCard.Location = new Point(0, 218);
            _siliconVfCard.Size = new Size(1040, 78);
            _siliconVfCard.Paint += PaintSiliconVfCard;
            _tab1Panel.Controls.Add(_siliconVfCard);

            _btnVfBclkMinus = new PillButton();
            _btnVfBclkMinus.Text = "-0.25";
            _btnVfBclkMinus.Font = _smallFont;
            _btnVfBclkMinus.AccentColor = DarkTheme.AccentCyan;
            _btnVfBclkMinus.CornerRadius = 6;
            _btnVfBclkMinus.Location = new Point(602, 10);
            _btnVfBclkMinus.Size = new Size(54, 28);
            _btnVfBclkMinus.Click += delegate
            {
                _previewBclkUserAdjusted = true;
                _previewBclkMhz = Math.Round(SiliconPredictor.ClampBclk(_previewBclkMhz - 0.25), 2, MidpointRounding.AwayFromZero);
                UpdateSiliconVfCardUi();
            };
            _siliconVfCard.Controls.Add(_btnVfBclkMinus);

            _btnVfBclkLive = new PillButton();
            _btnVfBclkLive.Text = "100.00 MHz (Live)";
            _btnVfBclkLive.Font = _smallFont;
            _btnVfBclkLive.AccentColor = DarkTheme.AccentCyan;
            _btnVfBclkLive.CornerRadius = 6;
            _btnVfBclkLive.Location = new Point(660, 10);
            _btnVfBclkLive.Size = new Size(146, 28);
            _btnVfBclkLive.Click += delegate
            {
                _previewBclkUserAdjusted = false;
                _previewBclkMhz = ResolveLiveBclkForPreview();
                UpdateSiliconVfCardUi();
            };
            _siliconVfCard.Controls.Add(_btnVfBclkLive);

            _btnVfBclkPlus = new PillButton();
            _btnVfBclkPlus.Text = "+0.25";
            _btnVfBclkPlus.Font = _smallFont;
            _btnVfBclkPlus.AccentColor = DarkTheme.AccentCyan;
            _btnVfBclkPlus.CornerRadius = 6;
            _btnVfBclkPlus.Location = new Point(810, 10);
            _btnVfBclkPlus.Size = new Size(54, 28);
            _btnVfBclkPlus.Click += delegate
            {
                _previewBclkUserAdjusted = true;
                _previewBclkMhz = Math.Round(SiliconPredictor.ClampBclk(_previewBclkMhz + 0.25), 2, MidpointRounding.AwayFromZero);
                UpdateSiliconVfCardUi();
            };
            _siliconVfCard.Controls.Add(_btnVfBclkPlus);

            _btnVfSweetSpot = new PillButton();
            _btnVfSweetSpot.Text = "Sweet Spot";
            _btnVfSweetSpot.Font = _smallFont;
            _btnVfSweetSpot.AccentColor = DarkTheme.AccentGreen;
            _btnVfSweetSpot.CornerRadius = 6;
            _btnVfSweetSpot.Location = new Point(868, 10);
            _btnVfSweetSpot.Size = new Size(156, 28);
            _btnVfSweetSpot.Click += delegate
            {
                if (_snapshot != null && _snapshot.SiliconModel != null && _snapshot.SiliconModel.HasHistory)
                {
                    _previewBclkUserAdjusted = true;
                    _previewBclkMhz = _snapshot.SiliconModel.SweetSpotZeroWeakestBclk;
                    UpdateSiliconVfCardUi();
                }
            };
            _siliconVfCard.Controls.Add(_btnVfSweetSpot);

            _btnSmartSeedToggle = new PillButton();
            _btnSmartSeedToggle.Text = "● Smart V/F Seed: ON (Faster, Fewer Crashes)";
            _btnSmartSeedToggle.Font = _smallFont;
            _btnSmartSeedToggle.AccentColor = DarkTheme.AccentGreen;
            _btnSmartSeedToggle.CornerRadius = 6;
            _btnSmartSeedToggle.Location = new Point(602, 42);
            _btnSmartSeedToggle.Size = new Size(422, 28);
            _btnSmartSeedToggle.Click += delegate
            {
                if (_snapshot != null && _snapshot.SiliconModel != null && _snapshot.SiliconModel.HasHistory)
                {
                    _useSmartVfSeed = !_useSmartVfSeed;
                    UpdateSiliconVfCardUi();
                    ShowTab1TransientBanner(
                        _useSmartVfSeed
                            ? "Smart V/F Seed enabled — Fresh runs will seed Phase 2/4/5 from your learned per-core V/F curve."
                            : "Smart V/F Seed disabled — Fresh runs will pass -IgnoreSiliconHistory and discover from scratch.",
                        _useSmartVfSeed ? DarkTheme.AccentGreen : DarkTheme.AccentAmber,
                        4500);
                }
            };
            _siliconVfCard.Controls.Add(_btnSmartSeedToggle);

            // Options & Launch Card (y = 304..368)
            _tuneOptionsCard = new DoubleBufferedPanel();
            _tuneOptionsCard.Location = new Point(0, 304);
            _tuneOptionsCard.Size = new Size(1040, 64);
            _tuneOptionsCard.Paint += PaintRoundedCardPanel;
            _tab1Panel.Controls.Add(_tuneOptionsCard);

            _btnModeDeepen = new PillButton();
            _btnModeDeepen.Text = "Deepen Existing (Skip Ph 0-3)";
            _btnModeDeepen.Font = _smallFont;
            _btnModeDeepen.AccentColor = DarkTheme.AccentGreen;
            _btnModeDeepen.Location = new Point(16, 13);
            _btnModeDeepen.Size = new Size(204, 38);
            _btnModeDeepen.Click += delegate
            {
                if (CanResumeSelectedProfile())
                {
                    if (_resumeInterruptedMode)
                    {
                        if (_snapshot == null || !_snapshot.IsRunActive)
                        {
                            OnLaunchTuneClicked(_btnLaunchTune, EventArgs.Empty);
                        }
                    }
                    else
                    {
                        _resumeInterruptedMode = true;
                        _deepenMode = false;
                        SyncTuneModeButtons();
                        _btnLaunchTune.PulseAttention();
                        ShowTab1TransientBanner(
                            string.Format(CultureInfo.InvariantCulture, "Resume mode selected (all completed progress preserved) — click '▶ Resume {0}' (or click Resume again) to continue.", _selectedTuneProfile),
                            DarkTheme.AccentGreen,
                            5000);
                    }
                }
                else if (_btnModeDeepen.Enabled)
                {
                    bool wasDeepen = _deepenMode;
                    _deepenMode = true;
                    _resumeInterruptedMode = false;
                    SyncTuneModeButtons();
                    _btnLaunchTune.PulseAttention();
                    ShowTab1TransientBanner(
                        string.Format(
                            CultureInfo.InvariantCulture,
                            wasDeepen
                                ? "Deepen mode active — click '▶ Deepen {0}' to skip Phases 0-3 and start Phase 4."
                                : "Deepen mode selected — click '▶ Deepen {0}' to skip Phases 0-3.",
                            _selectedTuneProfile),
                        DarkTheme.AccentGreen,
                        4500);
                }
            };
            _tuneOptionsCard.Controls.Add(_btnModeDeepen);

            _btnModeFresh = new PillButton();
            _btnModeFresh.Text = "Start Fresh (CO = 0)";
            _btnModeFresh.Font = _smallFont;
            _btnModeFresh.AccentColor = DarkTheme.AccentCyan;
            _btnModeFresh.Location = new Point(228, 13);
            _btnModeFresh.Size = new Size(150, 38);
            _btnModeFresh.Click += delegate
            {
                bool wasFresh = (!_deepenMode && !_resumeInterruptedMode);
                _deepenMode = false;
                _resumeInterruptedMode = false;
                SyncTuneModeButtons();
                if (CanResumeSelectedProfile() && !wasFresh)
                {
                    ShowTab1TransientBanner(
                        "Start Fresh selected — launching will archive your paused progress and restart from Phase 0 (CO = 0).",
                        DarkTheme.AccentAmber,
                        5000);
                }
            };
            _tuneOptionsCard.Controls.Add(_btnModeFresh);

            _btnRunAbBench = new PillButton();
            _btnRunAbBench.Text = "Run A/B Bench";
            _btnRunAbBench.Font = _smallFont;
            _btnRunAbBench.AccentColor = DarkTheme.AccentPurple;
            _btnRunAbBench.Location = new Point(386, 13);
            _btnRunAbBench.Size = new Size(154, 38);
            _btnRunAbBench.Click += OnRunAbBenchClicked;
            _tuneOptionsCard.Controls.Add(_btnRunAbBench);

            _btnLaunchTune = new PillButton();
            _btnLaunchTune.Text = "▶ Start Standard";
            _btnLaunchTune.Font = _btnFont;
            _btnLaunchTune.IsPrimary = true;
            _btnLaunchTune.AccentColor = DarkTheme.AccentCyan;
            _btnLaunchTune.Location = new Point(550, 12);
            _btnLaunchTune.Size = new Size(180, 40);
            _btnLaunchTune.Click += OnLaunchTuneClicked;
            _tuneOptionsCard.Controls.Add(_btnLaunchTune);

            _btnStopRun = new PillButton();
            _btnStopRun.Text = "Stop Active Run";
            _btnStopRun.Font = _btnFont;
            _btnStopRun.AccentColor = DarkTheme.AccentRed;
            _btnStopRun.Location = new Point(738, 12);
            _btnStopRun.Size = new Size(138, 40);
            _btnStopRun.Click += OnStopRunClicked;
            _tuneOptionsCard.Controls.Add(_btnStopRun);

            _btnOpenWebCharts = new PillButton();
            _btnOpenWebCharts.Text = "Open Web Charts";
            _btnOpenWebCharts.Font = _btnFont;
            _btnOpenWebCharts.AccentColor = DarkTheme.AccentCyan;
            _btnOpenWebCharts.Location = new Point(884, 12);
            _btnOpenWebCharts.Size = new Size(140, 40);
            _btnOpenWebCharts.Click += delegate
            {
                _btnOpenWebCharts.ShowTransientFeedback("✓ Opening...", DarkTheme.AccentCyan, 1200);
                StateService.OpenWebChartsInBrowser(_repoRoot, 8484);
            };
            _tuneOptionsCard.Controls.Add(_btnOpenWebCharts);

            // Simple Mode Idle CTA Card (left, x = 0..684)
            _simpleTuneCtaCard = new DoubleBufferedPanel();
            _simpleTuneCtaCard.Location = new Point(0, 320);
            _simpleTuneCtaCard.Size = new Size(684, 160);
            _simpleTuneCtaCard.Visible = false;
            _simpleTuneCtaCard.Paint += PaintSimpleTuneCtaCard;
            _tab1Panel.Controls.Add(_simpleTuneCtaCard);

            _btnSimpleLaunchTune = new PillButton();
            _btnSimpleLaunchTune.Text = "▶ Start Standard";
            _btnSimpleLaunchTune.Font = _btnFont;
            _btnSimpleLaunchTune.IsPrimary = true;
            _btnSimpleLaunchTune.AccentColor = DarkTheme.AccentCyan;
            _btnSimpleLaunchTune.CornerRadius = 9;
            _btnSimpleLaunchTune.Location = new Point(432, 56);
            _btnSimpleLaunchTune.Size = new Size(230, 48);
            _btnSimpleLaunchTune.Click += delegate
            {
                if (!IsExpertMode() && IsSimpleTuneMaxDepthSelected())
                {
                    SelectTab(0);
                    return;
                }
                OnLaunchTuneClicked(_btnSimpleLaunchTune, EventArgs.Empty);
            };
            _simpleTuneCtaCard.Controls.Add(_btnSimpleLaunchTune);

            // Live Progress & Recent Events Card (left, x = 0..766 in Expert; 0..684 calm live focus in Simple Running)
            _liveProgressCard = new DoubleBufferedPanel();
            _liveProgressCard.Location = new Point(0, 376);
            _liveProgressCard.Size = new Size(766, 200);
            _liveProgressCard.Paint += PaintLiveProgressCard;
            _tab1Panel.Controls.Add(_liveProgressCard);

            _btnSimpleStopRun = new PillButton();
            _btnSimpleStopRun.Text = "■ Pause & Reset to Safe Stock";
            _btnSimpleStopRun.Font = _btnFont;
            _btnSimpleStopRun.AccentColor = DarkTheme.AccentRed;
            _btnSimpleStopRun.CornerRadius = 9;
            _btnSimpleStopRun.Location = new Point(26, 398);
            _btnSimpleStopRun.Size = new Size(274, 42);
            _btnSimpleStopRun.Visible = false;
            _btnSimpleStopRun.Click += OnStopRunClicked;
            _liveProgressCard.Controls.Add(_btnSimpleStopRun);

            _eventsListBox = new ListBox();
            _eventsListBox.Location = new Point(16, 72);
            _eventsListBox.Size = new Size(734, 116);
            _eventsListBox.BackColor = DarkTheme.BgInput;
            _eventsListBox.ForeColor = DarkTheme.TextSecondary;
            _eventsListBox.BorderStyle = BorderStyle.None;
            _eventsListBox.Font = _monoFont;
            _eventsListBox.DrawMode = DrawMode.OwnerDrawFixed;
            _eventsListBox.ItemHeight = 22;
            _eventsListBox.DrawItem += DrawEventItem;
            _liveProgressCard.Controls.Add(_eventsListBox);

            // Phone Live Monitor LAN QR Card (right, x = 780..1040, y = 376..576)
            _lanQrCard = new DoubleBufferedPanel();
            _lanQrCard.Location = new Point(780, 376);
            _lanQrCard.Size = new Size(260, 200);
            _lanQrCard.Paint += PaintLanQrCard;
            _tab1Panel.Controls.Add(_lanQrCard);

            _lanQrDisplay = new QrDisplayControl();
            _lanQrDisplay.EmptyText = "Connect PC to Wi-Fi / LAN\nto show Phone Monitor QR";
            _lanQrDisplay.Location = new Point(74, 28);
            _lanQrDisplay.Size = new Size(112, 112);
            _lanQrDisplay.Cursor = Cursors.Hand;
            _lanQrDisplay.Click += delegate { CopyLanMonitorUrl(); };
            _lanQrCard.Controls.Add(_lanQrDisplay);

            _lblLanQrUrl = new Label();
            _lblLanQrUrl.UseMnemonic = false;
            _lblLanQrUrl.AutoEllipsis = true;
            _lblLanQrUrl.Font = _monoFont;
            _lblLanQrUrl.ForeColor = DarkTheme.AccentCyan;
            _lblLanQrUrl.BackColor = Color.Transparent;
            _lblLanQrUrl.TextAlign = ContentAlignment.MiddleCenter;
            _lblLanQrUrl.Location = new Point(8, 142);
            _lblLanQrUrl.Size = new Size(244, 20);
            _lanQrCard.Controls.Add(_lblLanQrUrl);

            _btnCopyLanQrUrl = new PillButton();
            _btnCopyLanQrUrl.Text = "Copy Phone Link";
            _btnCopyLanQrUrl.Font = _smallFont;
            _btnCopyLanQrUrl.AccentColor = DarkTheme.AccentCyan;
            _btnCopyLanQrUrl.Location = new Point(38, 164);
            _btnCopyLanQrUrl.Size = new Size(184, 28);
            _btnCopyLanQrUrl.Click += delegate { CopyLanMonitorUrl(); };
            _lanQrCard.Controls.Add(_btnCopyLanQrUrl);
        }

        private double ResolveLiveBclkForPreview()
        {
            if (_snapshot != null && _snapshot.SiliconModel != null && _snapshot.SiliconModel.LiveBclkMhz >= 95.0)
            {
                return _snapshot.SiliconModel.LiveBclkMhz;
            }
            if (_snapshot != null && _snapshot.LiveCpu != null && _snapshot.LiveCpu.BclkMhz >= 95.0)
            {
                return _snapshot.LiveCpu.BclkMhz;
            }
            return 100.0;
        }

        private static string FormatCompactBclkLabel(double bclkMhz)
        {
            double scaled = bclkMhz * 10.0;
            bool hasHundredths = Math.Abs(scaled - Math.Round(scaled)) > 0.01;
            return string.Format(CultureInfo.InvariantCulture, hasHundredths ? "{0:F2}" : "{0:F1}", bclkMhz);
        }

        private void UpdateSiliconVfCardUi()
        {
            if (_siliconVfCard == null) return;
            SiliconVfModel model = (_snapshot != null) ? _snapshot.SiliconModel : null;
            bool hasHistory = (model != null && model.HasHistory);
            double liveBclk = ResolveLiveBclkForPreview();
            if (!hasHistory || !_previewBclkUserAdjusted)
            {
                _previewBclkMhz = liveBclk;
            }

            if (_btnVfBclkMinus != null) _btnVfBclkMinus.Enabled = hasHistory;
            if (_btnVfBclkPlus != null) _btnVfBclkPlus.Enabled = hasHistory;
            if (_btnVfBclkLive != null)
            {
                bool isLive = Math.Abs(_previewBclkMhz - liveBclk) < 0.01;
                _btnVfBclkLive.Enabled = hasHistory;
                _btnVfBclkLive.Selected = hasHistory && !isLive;
                _btnVfBclkLive.Text = isLive
                    ? string.Format(CultureInfo.InvariantCulture, "{0:F2} MHz (Live)", _previewBclkMhz)
                    : string.Format(CultureInfo.InvariantCulture, "{0:F2} MHz ↺ Live", _previewBclkMhz);
            }
            if (_btnVfSweetSpot != null)
            {
                _btnVfSweetSpot.Enabled = hasHistory;
                if (hasHistory)
                {
                    _btnVfSweetSpot.Text = string.Format(CultureInfo.InvariantCulture, "Sweet Spot ({0:F1})", model.SweetSpotZeroWeakestBclk);
                    _btnVfSweetSpot.Selected = Math.Abs(_previewBclkMhz - model.SweetSpotZeroWeakestBclk) < 0.05;
                    _btnVfSweetSpot.AccentColor = DarkTheme.AccentGreen;
                }
                else
                {
                    _btnVfSweetSpot.Text = "Sweet Spot";
                    _btnVfSweetSpot.Selected = false;
                    _btnVfSweetSpot.AccentColor = DarkTheme.TextMuted;
                }
            }
            if (_btnSmartSeedToggle != null)
            {
                _btnSmartSeedToggle.Enabled = hasHistory;
                if (!hasHistory)
                {
                    _btnSmartSeedToggle.Text = "○ Smart V/F Seed: Learns After 1st Completed Run";
                    _btnSmartSeedToggle.Selected = false;
                    _btnSmartSeedToggle.AccentColor = DarkTheme.TextMuted;
                }
                else if (_useSmartVfSeed)
                {
                    _btnSmartSeedToggle.Text = "● Smart V/F Seed: ON (Faster, Fewer Crashes)";
                    _btnSmartSeedToggle.Selected = true;
                    _btnSmartSeedToggle.AccentColor = DarkTheme.AccentGreen;
                }
                else
                {
                    _btnSmartSeedToggle.Text = "○ Smart V/F Seed: OFF (-IgnoreSiliconHistory)";
                    _btnSmartSeedToggle.Selected = false;
                    _btnSmartSeedToggle.AccentColor = DarkTheme.AccentAmber;
                }
            }
            _siliconVfCard.Invalidate();
        }

        private void PaintSiliconVfCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            SiliconVfModel model = (_snapshot != null) ? _snapshot.SiliconModel : null;
            bool hasHistory = (model != null && model.HasHistory);
            SiliconVfPrediction pred = hasHistory ? SiliconPredictor.PredictAtBclk(model, _previewBclkMhz) : null;
            bool exceedsCeiling = (pred != null && pred.HasHistory && pred.ExceedsCeilingCores > 0);

            Color accentCol = !hasHistory
                ? DarkTheme.Border
                : (exceedsCeiling ? DarkTheme.AccentAmber : DarkTheme.AccentCyan);
            Color borderCol = !hasHistory
                ? DarkTheme.Border
                : (exceedsCeiling ? Color.FromArgb(155, DarkTheme.AccentAmber) : Color.FromArgb(115, DarkTheme.AccentCyan));

            Rectangle card = new Rectangle(0, 0, _siliconVfCard.Width - 1, _siliconVfCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(borderCol, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, card, 10);
                DarkTheme.DrawRoundedRect(g, bp, card, 10);
            }

            using (SolidBrush bar = new SolidBrush(hasHistory ? accentCol : DarkTheme.TextMuted))
            {
                DarkTheme.FillRoundedRect(g, bar, new Rectangle(1, 10, 3, _siliconVfCard.Height - 20), 2);
            }

            if (!IsExpertMode())
            {
                // Simple Mode: sleek single-row Smart Silicon Memory pill (hides BCLK2 stepper & -IgnoreSiliconHistory)
                Color pillCol = hasHistory ? DarkTheme.AccentGreen : DarkTheme.AccentCyan;
                string pillTxt = hasHistory ? "✓ Smart Silicon Memory Active" : "○ Smart Silicon Memory Ready";
                Size pSz = TextRenderer.MeasureText(g, pillTxt, _badgeFont, new Size(260, 26), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int pw = Math.Min(250, Math.Max(180, pSz.Width + 24));
                Rectangle pRect = new Rectangle(16, (_siliconVfCard.Height - 28) / 2, pw, 28);
                using (SolidBrush pb = new SolidBrush(Color.FromArgb(30, pillCol)))
                using (Pen pp = new Pen(Color.FromArgb(140, pillCol), 1))
                {
                    DarkTheme.FillRoundedRect(g, pb, pRect, 14);
                    DarkTheme.DrawRoundedRect(g, pp, pRect, 14);
                }
                DarkTheme.DrawCenteredPillText(g, pillTxt, _badgeFont, pRect, pillCol, TextFormatFlags.EndEllipsis);

                int dispCount = model.RunCount > 0 ? model.RunCount : model.KnotCount;
                string simpleSub = hasHistory
                    ? string.Format(CultureInfo.InvariantCulture, "Learned from {0} run{1} — faster tuning, fewer crashes.", dispCount, (dispCount == 1) ? string.Empty : "s")
                    : "Learns your chip automatically after your first run.";
                TextRenderer.DrawText(
                    g,
                    simpleSub,
                    _bodyFont,
                    new Rectangle(pRect.Right + 14, 0, Math.Max(180, _siliconVfCard.Width - pRect.Right - 220), _siliconVfCard.Height),
                    DarkTheme.TextPrimary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

                TextRenderer.DrawText(
                    g,
                    "Switch to Expert for BCLK2",
                    _smallFont,
                    new Rectangle(_siliconVfCard.Width - 200, 0, 184, _siliconVfCard.Height),
                    DarkTheme.TextMuted,
                    TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                return;
            }

            // Row 1 (Left x=16..592, y=10..34): Title + Learned Badge + Emerald Sweet-Spot Pill
            string hdrText = "Silicon V/F Memory";
            Size hdrSize = TextRenderer.MeasureText(g, hdrText, _sectionTitleFont, new Size(200, 24), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int curX = 16;
            TextRenderer.DrawText(
                g,
                hdrText,
                _sectionTitleFont,
                new Rectangle(curX, 10, hdrSize.Width + 4, 24),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            curX += hdrSize.Width + 10;

            string learnedText;
            Color learnedCol;
            if (hasHistory)
            {
                if (model.KnotCount == 1 && model.SourceBclks.Count > 0)
                {
                    learnedText = string.Format(CultureInfo.InvariantCulture, "1 BCLK Learned ({0:F1} MHz)", model.SourceBclks[0]);
                }
                else if (model.SourceBclks.Count >= 2)
                {
                    learnedText = string.Format(
                        CultureInfo.InvariantCulture,
                        "{0} BCLKs Learned ({1:F1}–{2:F1} MHz)",
                        model.KnotCount,
                        model.SourceBclks[0],
                        model.SourceBclks[model.SourceBclks.Count - 1]);
                }
                else
                {
                    learnedText = string.Format(CultureInfo.InvariantCulture, "{0} BCLKs Learned", model.KnotCount);
                }
                learnedCol = DarkTheme.AccentCyan;
            }
            else
            {
                learnedText = "Cold Start — 1st Run Learns Your Chip";
                learnedCol = DarkTheme.TextSecondary;
            }

            int maxLeftRight = 592;
            Size learnedSize = TextRenderer.MeasureText(g, learnedText, _badgeFont, new Size(340, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
            int learnedW = Math.Min(maxLeftRight - curX, Math.Max(110, learnedSize.Width + 18));
            if (learnedW > 40)
            {
                Rectangle learnedRect = new Rectangle(curX, 11, learnedW, 22);
                using (SolidBrush lb = new SolidBrush(Color.FromArgb(hasHistory ? 28 : 22, learnedCol)))
                using (Pen lp = new Pen(Color.FromArgb(hasHistory ? 130 : 90, learnedCol), 1))
                {
                    DarkTheme.FillRoundedRect(g, lb, learnedRect, 11);
                    DarkTheme.DrawRoundedRect(g, lp, learnedRect, 11);
                }
                DarkTheme.DrawCenteredPillText(g, learnedText, _badgeFont, learnedRect, learnedCol, TextFormatFlags.EndEllipsis);
                curX += learnedW + 8;
            }

            if (hasHistory && curX < maxLeftRight - 90)
            {
                string sweetText = string.Format(CultureInfo.InvariantCulture, "Sweet Spot: ~{0:F1} MHz", model.SweetSpotZeroWeakestBclk);
                Size sweetSize = TextRenderer.MeasureText(g, sweetText, _badgeFont, new Size(210, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int sweetW = Math.Min(maxLeftRight - curX, Math.Max(104, sweetSize.Width + 18));
                Rectangle sweetRect = new Rectangle(curX, 11, sweetW, 22);
                using (SolidBrush sb = new SolidBrush(Color.FromArgb(30, DarkTheme.AccentGreen)))
                using (Pen sp = new Pen(Color.FromArgb(145, DarkTheme.AccentGreen), 1))
                {
                    DarkTheme.FillRoundedRect(g, sb, sweetRect, 11);
                    DarkTheme.DrawRoundedRect(g, sp, sweetRect, 11);
                }
                DarkTheme.DrawCenteredPillText(g, sweetText, _badgeFont, sweetRect, DarkTheme.AccentGreen, TextFormatFlags.EndEllipsis);
            }

            // Row 2 (Left x=16..592, y=42..68): Predicted Per-Core CO Strip
            Rectangle stripRect = new Rectangle(16, 42, 576, 26);
            using (SolidBrush stripBg = new SolidBrush(DarkTheme.BgInput))
            using (Pen stripPen = new Pen(exceedsCeiling ? Color.FromArgb(120, DarkTheme.AccentAmber) : DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, stripBg, stripRect, 6);
                DarkTheme.DrawRoundedRect(g, stripPen, stripRect, 6);
            }

            Rectangle stripTextRect = new Rectangle(stripRect.X + 8, stripRect.Y, stripRect.Width - 16, stripRect.Height);
            if (!hasHistory || pred == null || !pred.HasHistory)
            {
                TextRenderer.DrawText(
                    g,
                    "Complete any tuning run on this CPU to model its V/F curve and solve its Zero-CO BCLK2 sweet spot.",
                    _smallFont,
                    stripTextRect,
                    DarkTheme.TextSecondary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                return;
            }

            string bclkLbl = FormatCompactBclkLabel(pred.TargetBclkMhz);
            string peakLbl = pred.PredictedPeakFmaxMhz > 0
                ? string.Format(CultureInfo.InvariantCulture, " (~{0} MHz)", pred.PredictedPeakFmaxMhz)
                : string.Empty;

            if (exceedsCeiling)
            {
                bool severe = pred.PredictedCores.Count > 0 && (pred.ExceedsCeilingCores * 2 >= pred.PredictedCores.Count);
                Color warnCol = severe ? DarkTheme.AccentRed : DarkTheme.AccentAmber;
                string limitSuffix = (model.CeilingLimitBclk > 0.0)
                    ? string.Format(CultureInfo.InvariantCulture, " • Cap ~{0:F1} MHz", model.CeilingLimitBclk)
                    : string.Empty;
                string warnText = string.Format(
                    CultureInfo.InvariantCulture,
                    "⚠ {0} MHz{1} → Exceeds +{2} CO ceiling on {3} core{4}{5}",
                    bclkLbl,
                    peakLbl,
                    pred.EffectiveCoMax,
                    pred.ExceedsCeilingCores,
                    pred.ExceedsCeilingCores == 1 ? string.Empty : "s",
                    limitSuffix);
                TextRenderer.DrawText(
                    g,
                    warnText,
                    _monoFont,
                    stripTextRect,
                    warnCol,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                return;
            }

            string lineText = BuildVfPredictionSummaryLine(pred, bclkLbl, peakLbl, g, stripTextRect.Width);
            TextRenderer.DrawText(
                g,
                lineText,
                _monoFont,
                stripTextRect,
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        private string BuildVfPredictionSummaryLine(SiliconVfPrediction pred, string bclkLbl, string peakLbl, Graphics g, int maxWidth)
        {
            int n = pred.PredictedCores.Count;
            if (n > 0 && n <= 8)
            {
                StringBuilder coresSb = new StringBuilder();
                for (int i = 0; i < n; i++)
                {
                    if (i > 0) coresSb.Append(' ');
                    SiliconCorePrediction cp = pred.PredictedCores[i];
                    coresSb.AppendFormat(CultureInfo.InvariantCulture, "C{0}:{1}", cp.LogicalCore, cp.PredFinal);
                }
                string full = string.Format(
                    CultureInfo.InvariantCulture,
                    "Preview {0} MHz{1} → {2} (Avg {3:F1} • {4})",
                    bclkLbl,
                    peakLbl,
                    coresSb.ToString(),
                    pred.PredictedAvgFinalCo,
                    pred.Confidence);
                Size szFull = TextRenderer.MeasureText(g, full, _monoFont, new Size(2000, 24), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                if (szFull.Width <= maxWidth)
                {
                    return full;
                }

                string compact = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} MHz{1} → {2} (Avg {3:F1} • {4})",
                    bclkLbl,
                    peakLbl,
                    coresSb.ToString(),
                    pred.PredictedAvgFinalCo,
                    pred.Confidence);
                Size szCompact = TextRenderer.MeasureText(g, compact, _monoFont, new Size(2000, 24), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                if (szCompact.Width <= maxWidth)
                {
                    return compact;
                }
                return string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} MHz → {1} (Avg {2:F1})",
                    bclkLbl,
                    coresSb.ToString(),
                    pred.PredictedAvgFinalCo);
            }

            int minCo = 999;
            int maxCo = -999;
            for (int i = 0; i < n; i++)
            {
                int v = pred.PredictedCores[i].PredFinal;
                if (v < minCo) minCo = v;
                if (v > maxCo) maxCo = v;
            }
            return string.Format(
                CultureInfo.InvariantCulture,
                "Preview {0} MHz{1} → {2}C Avg {3:F1} CO (Range {4}..{5} • {6})",
                bclkLbl,
                peakLbl,
                n,
                pred.PredictedAvgFinalCo,
                minCo,
                maxCo,
                pred.Confidence);
        }

        private void CopyLanMonitorUrl()
        {
            if (!string.IsNullOrEmpty(_currentLanQrUrl))
            {
                CopyToClipboardSafe(_currentLanQrUrl);
                if (_btnCopyLanQrUrl != null)
                {
                    _btnCopyLanQrUrl.ShowTransientFeedback("✓ Copied Link!", DarkTheme.AccentGreen, 1500);
                }
                ShowTab1TransientBanner("Copied Phone Live Monitor link (" + _currentLanQrUrl + ") to clipboard.", DarkTheme.AccentGreen, 4000);
            }
        }

        private bool IsSimpleTuneMaxDepthSelected()
        {
            if (!HasExistingMatchingCompletedTune()) return false;
            if (IsInterruptedResumableState()) return false;
            if (!_deepenMode) return false;
            return StateService.GetProfileRank(_snapshot.State.ProfileName) >= 4;
        }

        private void PaintSimpleTuneHeaderPanel(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            bool hasExisting = HasExistingMatchingCompletedTune();
            bool isInterrupted = IsInterruptedResumableState();

            if (hasExisting)
            {
                string pillText = "✓ Active: " + FormatExistingTuneSummary();
                Size sz = TextRenderer.MeasureText(g, pillText, _badgeFont, new Size(540, 30), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int pw = Math.Min(560, Math.Max(190, sz.Width + 28));
                Rectangle pillRect = new Rectangle(0, 6, pw, 32);
                using (SolidBrush pb = new SolidBrush(Color.FromArgb(24, DarkTheme.AccentGreen)))
                using (Pen pp = new Pen(Color.FromArgb(150, DarkTheme.AccentGreen), 1.2f))
                {
                    DarkTheme.FillRoundedRect(g, pb, pillRect, 16);
                    DarkTheme.DrawRoundedRect(g, pp, pillRect, 16);
                }
                DarkTheme.DrawCenteredPillText(g, pillText, _badgeFont, pillRect, DarkTheme.AccentGreen, TextFormatFlags.EndEllipsis);
            }
            else if (isInterrupted)
            {
                string pausedText = string.Format(
                    CultureInfo.InvariantCulture,
                    "⏸ Paused {0} Tune — Progress Saved",
                    FormatWizardSpanName(_snapshot != null && _snapshot.State != null ? _snapshot.State.ProfileName : "Standard"));
                Size sz = TextRenderer.MeasureText(g, pausedText, _badgeFont, new Size(540, 30), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int pw = Math.Min(560, Math.Max(220, sz.Width + 28));
                Rectangle pillRect = new Rectangle(0, 6, pw, 32);
                using (SolidBrush pb = new SolidBrush(Color.FromArgb(26, DarkTheme.AccentAmber)))
                using (Pen pp = new Pen(Color.FromArgb(150, DarkTheme.AccentAmber), 1.2f))
                {
                    DarkTheme.FillRoundedRect(g, pb, pillRect, 16);
                    DarkTheme.DrawRoundedRect(g, pp, pillRect, 16);
                }
                DarkTheme.DrawCenteredPillText(g, pausedText, _badgeFont, pillRect, DarkTheme.AccentAmber, TextFormatFlags.EndEllipsis);
            }
            else
            {
                TextRenderer.DrawText(
                    g,
                    "Pick How Long to Tune",
                    _sectionTitleFont,
                    new Rectangle(2, 2, 340, 22),
                    DarkTheme.TextPrimary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(
                    g,
                    "Choose any time span below — restarts happen automatically.",
                    _smallFont,
                    new Rectangle(2, 23, 560, 18),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }

            // Segmented container frame behind Deepen / Start Fresh toggle pills
            if ((hasExisting || isInterrupted) && _btnSimpleModeDeepen != null && _btnSimpleModeDeepen.Visible)
            {
                Rectangle track = new Rectangle(680, 0, 359, 43);
                using (SolidBrush tb = new SolidBrush(DarkTheme.BgInput))
                using (Pen tp = new Pen(DarkTheme.Border, 1))
                {
                    DarkTheme.FillRoundedRect(g, tb, track, 10);
                    DarkTheme.DrawRoundedRect(g, tp, track, 10);
                }
            }
        }

        private void PaintSimpleTuneCtaCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle r = new Rectangle(0, 0, _simpleTuneCtaCard.Width - 1, _simpleTuneCtaCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 12);
                DarkTheme.DrawRoundedRect(g, bp, r, 12);
            }

            string spanName = FormatWizardSpanName(_selectedTuneProfile);
            bool canResume = CanResumeSelectedProfile();
            bool hasExisting = HasExistingMatchingCompletedTune();
            bool isMaxDepth = IsSimpleTuneMaxDepthSelected();
            bool isDeepen = !canResume && _deepenMode && CanDeepenSelectedProfile();

            string title;
            string sub;
            if (canResume && _resumeInterruptedMode)
            {
                title = "Ready to resume your " + spanName + " tune";
                sub = "Picks up right where it paused — all completed progress stays saved.";
            }
            else if (isMaxDepth)
            {
                title = "Full Week tune is already complete";
                sub = "You already have our deepest stability test. Switch to 'Start Fresh' above to re-run.";
            }
            else if (isDeepen)
            {
                title = "Ready to deepen to " + spanName;
                sub = "PC may restart a few times — Undervolty resumes automatically.";
            }
            else if (hasExisting)
            {
                title = "Start fresh " + spanName + " tune (old tune stays saved)";
                sub = "PC may restart a few times — Undervolty resumes automatically.";
            }
            else
            {
                title = "Ready to start " + spanName + " tune";
                sub = "PC may restart a few times — Undervolty resumes automatically.";
            }

            int textW = 398;
            TextRenderer.DrawText(
                g,
                title,
                _wizardCtaFont,
                new Rectangle(24, 34, textW, 28),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            TextRenderer.DrawText(
                g,
                sub,
                _bodyFont,
                new Rectangle(24, 66, textW, 42),
                DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);

            SiliconVfModel model = (_snapshot != null) ? _snapshot.SiliconModel : null;
            if (model != null && model.HasHistory && !isMaxDepth)
            {
                TextRenderer.DrawText(
                    g,
                    "✓ Smart Silicon Memory active — faster tuning with fewer restarts",
                    _smallFont,
                    new Rectangle(24, 118, textW, 20),
                    DarkTheme.AccentGreen,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
        }

        private static string FormatSimpleLiveActivityText(AppSnapshot snap)
        {
            if (snap == null || snap.State == null) return "Preparing tuning session...";
            string stageLabel = StateService.ResolveDisplayStageLabel(snap);
            if (StateService.IsRapidCooldownStage(stageLabel))
            {
                return "Brief safe cooldown before resuming";
            }
            string phase = snap.State.CurrentPhase ?? string.Empty;
            if (phase.IndexOf("Phase0", StringComparison.OrdinalIgnoreCase) >= 0) return "Checking memory & baseline speed";
            if (phase.IndexOf("Phase1", StringComparison.OrdinalIgnoreCase) >= 0) return "Measuring power & temperature headroom";
            if (phase.IndexOf("Phase2", StringComparison.OrdinalIgnoreCase) >= 0) return "Finding each core's starting sweet spot";
            if (phase.IndexOf("Phase3", StringComparison.OrdinalIgnoreCase) >= 0) return "Checking each core for full boost speed";
            if (phase.IndexOf("Phase4", StringComparison.OrdinalIgnoreCase) >= 0) return "Testing each core individually";
            if (phase.IndexOf("Phase5", StringComparison.OrdinalIgnoreCase) >= 0) return "Testing all cores working together";
            if (phase.IndexOf("Phase6", StringComparison.OrdinalIgnoreCase) >= 0) return "Running long stability soak test";
            if (phase.IndexOf("Phase7", StringComparison.OrdinalIgnoreCase) >= 0) return "Measuring final speed & finishing up";
            return string.IsNullOrEmpty(stageLabel) ? "Tuning your processor safely" : stageLabel;
        }

        private static string FormatSimpleLatestEventLine(AppSnapshot snap)
        {
            if (snap != null && snap.RecentEvents != null && snap.RecentEvents.Count > 0)
            {
                for (int i = snap.RecentEvents.Count - 1; i >= 0; i--)
                {
                    LogEventEntry ev = snap.RecentEvents[i];
                    if (ev != null && !string.IsNullOrWhiteSpace(ev.Message))
                    {
                        string clean = ev.Message.Trim();
                        if (clean.Length > 105) clean = clean.Substring(0, 102).TrimEnd() + "...";
                        if (!clean.EndsWith(".", StringComparison.Ordinal) &&
                            !clean.EndsWith("!", StringComparison.Ordinal) &&
                            !clean.EndsWith("?", StringComparison.Ordinal))
                        {
                            clean += ".";
                        }
                        return clean;
                    }
                }
            }
            return "Testing each core safely in the background.";
        }

        private void PaintLanQrCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            bool isRunActive = _snapshot != null && _snapshot.IsRunActive;
            bool hasUrl = !string.IsNullOrEmpty(_currentLanQrUrl);

            Rectangle r = new Rectangle(0, 0, _lanQrCard.Width - 1, _lanQrCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(isRunActive ? Color.FromArgb(145, DarkTheme.AccentCyan) : DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, IsExpertMode() ? 10 : 12);
                DarkTheme.DrawRoundedRect(g, bp, r, IsExpertMode() ? 10 : 12);
            }

            if (!IsExpertMode())
            {
                if (isRunActive)
                {
                    TextRenderer.DrawText(
                        g,
                        "Watch on Your Phone",
                        _brandTitleFont,
                        new Rectangle(16, 28, _lanQrCard.Width - 32, 28),
                        DarkTheme.TextPrimary,
                        TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                    TextRenderer.DrawText(
                        g,
                        "Same Wi-Fi — no app needed",
                        _bodyFont,
                        new Rectangle(16, 58, _lanQrCard.Width - 32, 22),
                        DarkTheme.TextSecondary,
                        TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                }
                else
                {
                    TextRenderer.DrawText(
                        g,
                        "Watch on Your Phone",
                        _sectionTitleFont,
                        new Rectangle(148, 28, 178, 24),
                        DarkTheme.TextPrimary,
                        TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                    TextRenderer.DrawText(
                        g,
                        "Scan once started to check progress remotely.",
                        _smallFont,
                        new Rectangle(148, 56, 178, 42),
                        DarkTheme.TextSecondary,
                        TextFormatFlags.Left | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
                }
                return;
            }

            TextRenderer.DrawText(
                g,
                "Phone Live Monitor",
                _sectionTitleFont,
                new Rectangle(12, 5, 174, 21),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            Color pillCol = isRunActive
                ? DarkTheme.AccentGreen
                : (hasUrl ? DarkTheme.AccentCyan : DarkTheme.TextMuted);
            string pillText = isRunActive
                ? "LIVE"
                : (hasUrl ? "WI-FI" : "OFFLINE");

            Rectangle pillRect = new Rectangle(190, 6, 58, 19);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(32, pillCol)))
            using (Pen pp = new Pen(Color.FromArgb(145, pillCol), 1))
            {
                DarkTheme.FillRoundedRect(g, pb, pillRect, 9);
                DarkTheme.DrawRoundedRect(g, pp, pillRect, 9);
            }
            DarkTheme.DrawCenteredPillText(g, pillText, _badgeFont, pillRect, pillCol);
        }

        private void PaintRoundedCardPanel(object sender, PaintEventArgs e)
        {
            Control c = (Control)sender;
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle r = new Rectangle(0, 0, c.Width - 1, c.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(e.Graphics, bg, r, 10);
                DarkTheme.DrawRoundedRect(e.Graphics, bp, r, 10);
            }
        }

        private void PaintTuneBanner(object sender, PaintEventArgs e)
        {
            Color accent = DarkTheme.AccentCyan;
            if (_snapshot != null)
            {
                if (!_snapshot.IsRunActive && !string.IsNullOrEmpty(_tab1TransientBannerText))
                {
                    accent = _tab1TransientBannerColor;
                }
                else if (_snapshot.State.HasState && !_snapshot.CpuMatch.Matches)
                {
                    accent = DarkTheme.AccentAmber;
                }
                else if (_snapshot.IsRunActive)
                {
                    accent = StateService.IsRapidCooldownStage(StateService.ResolveDisplayStageLabel(_snapshot))
                        ? DarkTheme.AccentAmber
                        : DarkTheme.AccentCyan;
                }
                else if (_snapshot.HealthState == TrayHealthState.Aborted)
                {
                    accent = DarkTheme.AccentRed;
                }
                else if (IsInterruptedResumableState())
                {
                    accent = DarkTheme.AccentAmber;
                }
                else if (_snapshot.AdvisorReport != null && _snapshot.AdvisorReport.NeedsAnyBiosChange && !IsExpertMode())
                {
                    accent = DarkTheme.AccentAmber;
                }
                else if (_snapshot.CanDeepenRecommended)
                {
                    accent = DarkTheme.AccentGreen;
                }
                else if (_snapshot.AdvisorReport != null && _snapshot.AdvisorReport.NeedsAnyBiosChange)
                {
                    accent = DarkTheme.AccentAmber;
                }
            }
            e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle r = new Rectangle(0, 0, _tuneBannerPanel.Width - 1, _tuneBannerPanel.Height - 1);
            using (SolidBrush bg = new SolidBrush(Color.FromArgb(26, accent)))
            using (Pen bp = new Pen(Color.FromArgb(140, accent), 1))
            {
                DarkTheme.FillRoundedRect(e.Graphics, bg, r, 10);
                DarkTheme.DrawRoundedRect(e.Graphics, bp, r, 10);
            }
        }

        private void PaintLiveProgressCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            if (!IsExpertMode())
            {
                PaintSimpleLiveProgressCard(g);
                return;
            }

            Rectangle r = new Rectangle(0, 0, _liveProgressCard.Width - 1, _liveProgressCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 10);
                DarkTheme.DrawRoundedRect(g, bp, r, 10);
            }

            double pct = 0.0;
            string stageText = "Ready to start tuning";
            string rightMeta = "Idle";
            bool isRapidCooldown = false;
            if (_snapshot != null && (_snapshot.State.HasState || _snapshot.IsRunActive))
            {
                pct = Math.Max(0.0, Math.Min(100.0, _snapshot.State.Progress.PercentComplete));
                string activeProf = (_snapshot.IsRunActive && !string.IsNullOrEmpty(_snapshot.ActiveRunProfile))
                    ? _snapshot.ActiveRunProfile
                    : _snapshot.State.ProfileName;
                string displayStage = StateService.ResolveDisplayStageLabel(_snapshot);
                isRapidCooldown = _snapshot.IsRunActive && StateService.IsRapidCooldownStage(displayStage);
                stageText = string.Format(
                    CultureInfo.InvariantCulture,
                    "Run Progress  •  {0} ({1})",
                    string.IsNullOrEmpty(activeProf) ? "Custom" : activeProf,
                    displayStage);
                string elapsedStr = StateService.FormatElapsedShort(StateService.ResolveLiveElapsedSeconds(_snapshot));
                if (string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
                {
                    rightMeta = string.IsNullOrEmpty(elapsedStr)
                        ? "100%   •   Completed"
                        : string.Format(CultureInfo.InvariantCulture, "100%  •  Run Time: {0}", elapsedStr);
                }
                else if (!string.IsNullOrEmpty(elapsedStr))
                {
                    rightMeta = string.Format(CultureInfo.InvariantCulture, "{0:F0}%  •  Elapsed: {1}  •  ETA: {2}", pct, elapsedStr, _snapshot.State.Progress.EtaText);
                }
                else
                {
                    rightMeta = string.Format(CultureInfo.InvariantCulture, "{0:F0}%   •   ETA: {1}", pct, _snapshot.State.Progress.EtaText);
                }
            }

            int innerW = Math.Max(200, _liveProgressCard.Width - 32);
            int rightW = 286;
            int leftW = Math.Max(120, innerW - rightW - 8);

            TextRenderer.DrawText(
                g,
                stageText,
                _sectionTitleFont,
                new Rectangle(16, 10, leftW, 22),
                isRapidCooldown ? DarkTheme.AccentAmber : DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(
                g,
                rightMeta,
                _badgeFont,
                new Rectangle(16 + leftW + 8, 10, rightW, 22),
                isRapidCooldown ? DarkTheme.AccentAmber : DarkTheme.AccentCyan,
                TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            Rectangle barTrack = new Rectangle(16, 38, innerW, 12);
            using (SolidBrush tb = new SolidBrush(DarkTheme.BgInput))
            {
                DarkTheme.FillRoundedRect(g, tb, barTrack, 6);
            }
            int fillW = (int)Math.Round(barTrack.Width * (pct / 100.0));
            if (fillW > 6)
            {
                Rectangle fillRect = new Rectangle(barTrack.X, barTrack.Y, fillW, barTrack.Height);
                Color barStart = isRapidCooldown ? DarkTheme.AccentAmber : DarkTheme.AccentCyan;
                Color barEnd = isRapidCooldown ? Color.FromArgb(251, 191, 36) : DarkTheme.AccentGreen;
                using (LinearGradientBrush lgb = new LinearGradientBrush(fillRect, barStart, barEnd, LinearGradientMode.Horizontal))
                {
                    DarkTheme.FillRoundedRect(g, lgb, fillRect, 6);
                }
            }

            TextRenderer.DrawText(g, "Recent Events", _smallFont, new Rectangle(16, 53, 200, 17), DarkTheme.TextMuted, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
        }

        private void PaintSimpleLiveProgressCard(Graphics g)
        {
            double pct = 0.0;
            string activeProf = "Standard";
            string etaText = "Estimating...";
            bool isRapidCooldown = false;
            if (_snapshot != null && (_snapshot.State.HasState || _snapshot.IsRunActive))
            {
                pct = Math.Max(0.0, Math.Min(100.0, _snapshot.State.Progress.PercentComplete));
                activeProf = (_snapshot.IsRunActive && !string.IsNullOrEmpty(_snapshot.ActiveRunProfile))
                    ? _snapshot.ActiveRunProfile
                    : _snapshot.State.ProfileName;
                if (!string.IsNullOrEmpty(_snapshot.State.Progress.EtaText))
                {
                    etaText = _snapshot.State.Progress.EtaText;
                }
                isRapidCooldown = _snapshot.IsRunActive && StateService.IsRapidCooldownStage(StateService.ResolveDisplayStageLabel(_snapshot));
            }

            Color accent = isRapidCooldown ? DarkTheme.AccentAmber : DarkTheme.AccentCyan;
            Rectangle r = new Rectangle(0, 0, _liveProgressCard.Width - 1, _liveProgressCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(Color.FromArgb(120, accent), 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 12);
                DarkTheme.DrawRoundedRect(g, bp, r, 12);
            }

            // Top row: Glowing TUNING LIVE pill + Active tune name on right
            string statusPill = isRapidCooldown ? "● SAFE COOLDOWN" : "● TUNING LIVE";
            Rectangle pillRect = new Rectangle(26, 26, isRapidCooldown ? 156 : 138, 28);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(28, accent)))
            using (Pen pp = new Pen(Color.FromArgb(165, accent), 1.2f))
            {
                DarkTheme.FillRoundedRect(g, pb, pillRect, 14);
                DarkTheme.DrawRoundedRect(g, pp, pillRect, 14);
            }
            DarkTheme.DrawCenteredPillText(g, statusPill, _badgeFont, pillRect, accent);

            string tuneLbl = FormatWizardSpanName(activeProf) + " Tune";
            TextRenderer.DrawText(
                g,
                tuneLbl,
                _btnFont,
                new Rectangle(_liveProgressCard.Width - 240, 26, 214, 28),
                DarkTheme.TextSecondary,
                TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            // Hero percentage + plain-English activity on left; Time left + ETA on right
            string pctTxt = string.Format(CultureInfo.InvariantCulture, "{0:F0}%", pct);
            TextRenderer.DrawText(
                g,
                pctTxt,
                _simpleHeroPctFont,
                new Rectangle(26, 86, 180, 44),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            string activityTxt = FormatSimpleLiveActivityText(_snapshot);
            TextRenderer.DrawText(
                g,
                activityTxt,
                _brandTitleFont,
                new Rectangle(26, 134, 430, 28),
                DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            TextRenderer.DrawText(
                g,
                "Time left",
                _bodyFont,
                new Rectangle(_liveProgressCard.Width - 220, 96, 194, 20),
                DarkTheme.TextSecondary,
                TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            string cleanEta = etaText ?? string.Empty;
            if (cleanEta.EndsWith(" left", StringComparison.OrdinalIgnoreCase))
            {
                cleanEta = cleanEta.Substring(0, cleanEta.Length - 5).Trim();
            }
            if (cleanEta.EndsWith(" remaining", StringComparison.OrdinalIgnoreCase))
            {
                cleanEta = cleanEta.Substring(0, cleanEta.Length - 10).Trim();
            }
            TextRenderer.DrawText(
                g,
                cleanEta,
                _brandTitleFont,
                new Rectangle(_liveProgressCard.Width - 220, 120, 194, 28),
                accent,
                TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            string simpleElapsedStr = StateService.FormatElapsedShort(StateService.ResolveLiveElapsedSeconds(_snapshot));
            if (!string.IsNullOrEmpty(simpleElapsedStr))
            {
                TextRenderer.DrawText(
                    g,
                    "Elapsed: " + simpleElapsedStr,
                    _smallFont,
                    new Rectangle(_liveProgressCard.Width - 220, 150, 194, 20),
                    DarkTheme.TextMuted,
                    TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }

            // Sleek 14px rounded progress bar
            Rectangle barTrack = new Rectangle(26, 188, _liveProgressCard.Width - 52, 14);
            using (SolidBrush tb = new SolidBrush(DarkTheme.BgInput))
            using (Pen tbp = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, tb, barTrack, 7);
                DarkTheme.DrawRoundedRect(g, tbp, barTrack, 7);
            }
            int fillW = (int)Math.Round(barTrack.Width * (pct / 100.0));
            if (fillW > 8)
            {
                Rectangle fillRect = new Rectangle(barTrack.X, barTrack.Y, fillW, barTrack.Height);
                Color barEnd = isRapidCooldown ? Color.FromArgb(251, 191, 36) : DarkTheme.AccentGreen;
                using (LinearGradientBrush lgb = new LinearGradientBrush(fillRect, accent, barEnd, LinearGradientMode.Horizontal))
                {
                    DarkTheme.FillRoundedRect(g, lgb, fillRect, 7);
                }
            }

            // Calm single-box Latest summary (zero raw monospace log wall!)
            Rectangle latestBox = new Rectangle(26, 228, _liveProgressCard.Width - 52, 96);
            using (SolidBrush lb = new SolidBrush(DarkTheme.BgInput))
            using (Pen lp = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, lb, latestBox, 10);
                DarkTheme.DrawRoundedRect(g, lp, latestBox, 10);
            }
            TextRenderer.DrawText(
                g,
                _simpleStopRequested ? "STOP REQUESTED" : "LATEST UPDATE",
                _badgeFont,
                new Rectangle(latestBox.X + 16, latestBox.Y + 12, latestBox.Width - 32, 18),
                _simpleStopRequested ? DarkTheme.AccentAmber : accent,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(
                g,
                _simpleStopRequested
                    ? "Pause requested — resetting your CPU safely to stock CO = 0..."
                    : FormatSimpleLatestEventLine(_snapshot),
                _bodyFont,
                new Rectangle(latestBox.X + 16, latestBox.Y + 34, latestBox.Width - 32, 26),
                _simpleStopRequested ? DarkTheme.AccentAmber : DarkTheme.TextPrimary,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(
                g,
                "Restarts are normal — Undervolty resumes automatically where it left off.",
                _smallFont,
                new Rectangle(latestBox.X + 16, latestBox.Y + 62, latestBox.Width - 32, 20),
                DarkTheme.TextMuted,
                TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Bottom-right calm reassurance beside Stop button
            TextRenderer.DrawText(
                g,
                "Progress stays saved",
                _bodyFont,
                new Rectangle(_liveProgressCard.Width - 230, 398, 204, 42),
                DarkTheme.TextMuted,
                TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
        }

        private void DrawEventItem(object sender, DrawItemEventArgs e)
        {
            if (e.Index < 0 || e.Index >= _eventsListBox.Items.Count) return;
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgInput))
            {
                e.Graphics.FillRectangle(bg, e.Bounds);
            }
            string txt = _eventsListBox.Items[e.Index].ToString();
            Color col = DarkTheme.TextSecondary;
            if (txt.IndexOf("[SUCCESS]", StringComparison.OrdinalIgnoreCase) >= 0) col = DarkTheme.AccentGreen;
            else if (txt.IndexOf("[WARN]", StringComparison.OrdinalIgnoreCase) >= 0) col = DarkTheme.AccentAmber;
            else if (txt.IndexOf("[ERROR]", StringComparison.OrdinalIgnoreCase) >= 0) col = DarkTheme.AccentRed;
            else if (txt.IndexOf("[INFO]", StringComparison.OrdinalIgnoreCase) >= 0) col = DarkTheme.TextPrimary;

            TextRenderer.DrawText(e.Graphics, txt, _monoFont, e.Bounds, col, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
        }

        private void BuildTab2ProfilesAndCloud()
        {
            // Band 1: Action Bar Card (y = 0..64)
            _vaultActionCard = new DoubleBufferedPanel();
            _vaultActionCard.Location = new Point(0, 0);
            _vaultActionCard.Size = new Size(1040, 64);
            _vaultActionCard.Paint += PaintVaultActionCard;
            _tab2Panel.Controls.Add(_vaultActionCard);

            _btnVaultSaveCurrent = new PillButton();
            _btnVaultSaveCurrent.Text = "Save Current...";
            _btnVaultSaveCurrent.Font = _btnFont;
            _btnVaultSaveCurrent.IsPrimary = true;
            _btnVaultSaveCurrent.AccentColor = DarkTheme.AccentCyan;
            _btnVaultSaveCurrent.Location = new Point(382, 14);
            _btnVaultSaveCurrent.Size = new Size(136, 36);
            _btnVaultSaveCurrent.Click += OnSaveCurrentProfileClicked;
            _vaultActionCard.Controls.Add(_btnVaultSaveCurrent);

            _btnVaultView = new PillButton();
            _btnVaultView.Text = "View / QR...";
            _btnVaultView.Font = _btnFont;
            _btnVaultView.AccentColor = DarkTheme.AccentCyan;
            _btnVaultView.Location = new Point(526, 14);
            _btnVaultView.Size = new Size(114, 36);
            _btnVaultView.Click += OnViewSelectedProfileClicked;
            _vaultActionCard.Controls.Add(_btnVaultView);

            _btnVaultImport = new PillButton();
            _btnVaultImport.Text = "Import / Code...";
            _btnVaultImport.Font = _btnFont;
            _btnVaultImport.AccentColor = DarkTheme.AccentGreen;
            _btnVaultImport.Location = new Point(648, 14);
            _btnVaultImport.Size = new Size(138, 36);
            _btnVaultImport.Click += OnImportProfileClicked;
            _vaultActionCard.Controls.Add(_btnVaultImport);

            _btnVaultExport = new PillButton();
            _btnVaultExport.Text = "Export Selected...";
            _btnVaultExport.Font = _btnFont;
            _btnVaultExport.AccentColor = DarkTheme.AccentPurple;
            _btnVaultExport.Location = new Point(634, 14);
            _btnVaultExport.Size = new Size(126, 36);
            _btnVaultExport.Click += OnExportSelectedProfileClicked;
            _vaultActionCard.Controls.Add(_btnVaultExport);

            _btnVaultUsb = new PillButton();
            _btnVaultUsb.Text = "Create / Update USB...";
            _btnVaultUsb.Font = _btnFont;
            _btnVaultUsb.AccentColor = DarkTheme.AccentAmber;
            _btnVaultUsb.Location = new Point(766, 14);
            _btnVaultUsb.Size = new Size(176, 36);
            _btnVaultUsb.Click += OnCreateOrUpdateUsbClicked;
            _vaultActionCard.Controls.Add(_btnVaultUsb);

            _btnVaultRefresh = new PillButton();
            _btnVaultRefresh.Text = "Refresh";
            _btnVaultRefresh.Font = _smallFont;
            _btnVaultRefresh.AccentColor = DarkTheme.TextSecondary;
            _btnVaultRefresh.Location = new Point(950, 14);
            _btnVaultRefresh.Size = new Size(74, 36);
            _btnVaultRefresh.Click += delegate
            {
                RefreshData(false);
                _btnVaultRefresh.ShowTransientFeedback("✓ Done", DarkTheme.AccentGreen, 1200);
                SetVaultStatus("Refreshed local profile vault.", DarkTheme.AccentCyan);
            };
            _vaultActionCard.Controls.Add(_btnVaultRefresh);

            // Band 2: Saved Profiles Vault Comparison Table (y = 74..394)
            _profileVaultControl = new ProfileVaultControl();
            _profileVaultControl.Location = new Point(0, 74);
            _profileVaultControl.Size = new Size(1040, 320);
            _profileVaultControl.ProfileActionClicked += OnProfileRowActionClicked;
            _profileVaultControl.SelectedProfileChanged += delegate
            {
                bool hasSel = (_profileVaultControl.SelectedProfile != null);
                _btnVaultExport.Enabled = hasSel;
                if (_btnVaultView != null) _btnVaultView.Enabled = hasSel;
            };
            _tab2Panel.Controls.Add(_profileVaultControl);

            // Band 3: Opt-In Cloudflare Cloud Profile Vault Card (y = 404..578)
            _cloudVaultCard = new DoubleBufferedPanel();
            _cloudVaultCard.Location = new Point(0, 404);
            _cloudVaultCard.Size = new Size(1040, 174);
            _cloudVaultCard.Paint += PaintCloudVaultCard;
            _tab2Panel.Controls.Add(_cloudVaultCard);

            _btnCloudConsentToggle = new PillButton();
            _btnCloudConsentToggle.Text = "Cloud Backup Consent: Off (Opt In)";
            _btnCloudConsentToggle.Font = _smallFont;
            _btnCloudConsentToggle.AccentColor = DarkTheme.AccentGreen;
            _btnCloudConsentToggle.Location = new Point(16, 84);
            _btnCloudConsentToggle.Size = new Size(248, 30);
            _btnCloudConsentToggle.Click += OnToggleCloudConsentClicked;
            _cloudVaultCard.Controls.Add(_btnCloudConsentToggle);

            _lblVaultStatus = new Label();
            _lblVaultStatus.UseMnemonic = false;
            _lblVaultStatus.AutoEllipsis = true;
            _lblVaultStatus.Font = _smallFont;
            _lblVaultStatus.ForeColor = DarkTheme.TextSecondary;
            _lblVaultStatus.BackColor = Color.Transparent;
            _lblVaultStatus.TextAlign = ContentAlignment.MiddleRight;
            _lblVaultStatus.Location = new Point(272, 84);
            _lblVaultStatus.Size = new Size(266, 30);
            _cloudVaultCard.Controls.Add(_lblVaultStatus);

            _btnCloudCheck = new PillButton();
            _btnCloudCheck.Text = "Check / Restore Cloud Backups";
            _btnCloudCheck.Font = _btnFont;
            _btnCloudCheck.IsPrimary = true;
            _btnCloudCheck.AccentColor = DarkTheme.AccentCyan;
            _btnCloudCheck.Location = new Point(16, 124);
            _btnCloudCheck.Size = new Size(206, 36);
            _btnCloudCheck.Click += delegate
            {
                if (!IsExpertMode())
                {
                    OpenSimpleCloudRestoreDialog();
                }
                else
                {
                    TriggerCloudLookupAsync();
                }
            };
            _cloudVaultCard.Controls.Add(_btnCloudCheck);

            _btnCloudSyncAll = new PillButton();
            _btnCloudSyncAll.Text = "Sync Profiles to Cloud";
            _btnCloudSyncAll.Font = _btnFont;
            _btnCloudSyncAll.AccentColor = DarkTheme.AccentGreen;
            _btnCloudSyncAll.Location = new Point(230, 124);
            _btnCloudSyncAll.Size = new Size(164, 36);
            _btnCloudSyncAll.Click += OnSyncAllProfilesToCloudClicked;
            _cloudVaultCard.Controls.Add(_btnCloudSyncAll);

            _btnCloudDelete = new PillButton();
            _btnCloudDelete.Text = "Delete Cloud Data";
            _btnCloudDelete.Font = _btnFont;
            _btnCloudDelete.AccentColor = DarkTheme.AccentRed;
            _btnCloudDelete.Location = new Point(402, 124);
            _btnCloudDelete.Size = new Size(136, 36);
            _btnCloudDelete.Click += OnDeleteCloudDataClicked;
            _cloudVaultCard.Controls.Add(_btnCloudDelete);

            _cloudBackupsList = new CloudBackupsListControl();
            _cloudBackupsList.Location = new Point(552, 12);
            _cloudBackupsList.Size = new Size(472, 150);
            _cloudBackupsList.RestoreClicked += OnCloudBackupRestoreClicked;
            _cloudVaultCard.Controls.Add(_cloudBackupsList);
        }

        private void PaintVaultActionCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            if (!IsExpertMode())
            {
                bool hasCustomVaultStatus = !string.IsNullOrEmpty(_vaultStatusMessage);
                string subText = hasCustomVaultStatus
                    ? _vaultStatusMessage
                    : "Switch between saved undervolts anytime.";
                Color subColor = hasCustomVaultStatus ? _vaultStatusColor : DarkTheme.TextSecondary;
                TextRenderer.DrawText(
                    g,
                    "My Saved Tunes",
                    _brandTitleFont,
                    new Rectangle(2, 4, 520, 26),
                    DarkTheme.TextPrimary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
                TextRenderer.DrawText(
                    g,
                    subText,
                    _bodyFont,
                    new Rectangle(2, 32, 492, 20),
                    subColor,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                return;
            }

            Rectangle r = new Rectangle(0, 0, _vaultActionCard.Width - 1, _vaultActionCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, 10);
                DarkTheme.DrawRoundedRect(g, bp, r, 10);
            }

            TextRenderer.DrawText(g, "Profile Vault & USB", _sectionTitleFont, new Rectangle(16, 10, 254, 22), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);
            SiliconVfModel vf = (_snapshot != null) ? _snapshot.SiliconModel : null;
            if (vf != null && vf.HasHistory)
            {
                string sweetSub = string.Format(
                    CultureInfo.InvariantCulture,
                    "Zero-CO: ~{0:F1} MHz • Mean: ~{1:F1} MHz",
                    vf.SweetSpotZeroWeakestBclk,
                    vf.SweetSpotZeroMeanBclk);
                TextRenderer.DrawText(g, sweetSub, _smallFont, new Rectangle(16, 34, 254, 18), DarkTheme.AccentGreen, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
            else
            {
                TextRenderer.DrawText(g, "BIOS QR, 8-char codes, or USB appliance", _smallFont, new Rectangle(16, 34, 254, 18), DarkTheme.TextSecondary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
        }

        private int CountBackedUpProfilesForSimpleBadge()
        {
            int fetchedCnt = (_fetchedCloudProfiles != null) ? _fetchedCloudProfiles.Count : 0;
            int localSyncedCnt = 0;
            if (_snapshot != null && _snapshot.SavedProfiles != null)
            {
                for (int i = 0; i < _snapshot.SavedProfiles.Count; i++)
                {
                    if (!string.IsNullOrEmpty(_snapshot.SavedProfiles[i].CloudSyncedUtc))
                    {
                        localSyncedCnt++;
                    }
                }
            }
            return Math.Max(fetchedCnt, localSyncedCnt);
        }

        private void PaintCloudVaultCard(object sender, PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            Rectangle r = new Rectangle(0, 0, _cloudVaultCard.Width - 1, _cloudVaultCard.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(DarkTheme.Border, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, IsExpertMode() ? 10 : 12);
                DarkTheme.DrawRoundedRect(g, bp, r, IsExpertMode() ? 10 : 12);
            }

            bool optedIn = _snapshot != null && _snapshot.TelemetryConsent != null && _snapshot.TelemetryConsent.OptedIn;

            if (!IsExpertMode())
            {
                int backedCount = CountBackedUpProfilesForSimpleBadge();
                string titleTxt = "Automatic Cloud Backup";
                Size titleSz = TextRenderer.MeasureText(g, titleTxt, _sectionTitleFont, new Size(280, 24), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int titleW = Math.Min(260, titleSz.Width + 6);
                TextRenderer.DrawText(g, titleTxt, _sectionTitleFont, new Rectangle(18, 16, titleW, 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

                Color pillCol;
                string pillText;
                if (_cloudBusy)
                {
                    pillCol = DarkTheme.AccentCyan;
                    pillText = "Syncing...";
                }
                else if (optedIn)
                {
                    pillCol = DarkTheme.AccentGreen;
                    pillText = backedCount > 0
                        ? string.Format(CultureInfo.InvariantCulture, "✓ {0} Backed Up", backedCount)
                        : "✓ Active";
                }
                else
                {
                    pillCol = DarkTheme.TextMuted;
                    pillText = "Off";
                }

                Size pSz = TextRenderer.MeasureText(g, pillText, _badgeFont, new Size(160, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int pw = Math.Max(46, pSz.Width + 20);
                Rectangle pillRectSimple = new Rectangle(18 + titleW + 10, 17, pw, 22);
                using (SolidBrush pb = new SolidBrush(Color.FromArgb(optedIn || _cloudBusy ? 26 : 18, pillCol)))
                using (Pen pp = new Pen(Color.FromArgb(optedIn || _cloudBusy ? 145 : 95, pillCol), 1))
                {
                    DarkTheme.FillRoundedRect(g, pb, pillRectSimple, 11);
                    DarkTheme.DrawRoundedRect(g, pp, pillRectSimple, 11);
                }
                DarkTheme.DrawCenteredPillText(g, pillText, _badgeFont, pillRectSimple, pillCol);

                TextRenderer.DrawText(
                    g,
                    "Anonymous backup tied to your CPU & board — restores after Windows reinstalls.",
                    _bodyFont,
                    new Rectangle(18, 46, 700, 22),
                    DarkTheme.TextSecondary,
                    TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
                return;
            }

            TextRenderer.DrawText(g, "Cloud Profile Vault (Opt-In)", _sectionTitleFont, new Rectangle(16, 12, 206, 24), DarkTheme.TextPrimary, TextFormatFlags.Left | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            bool hasCloudItems = _fetchedCloudProfiles != null && _fetchedCloudProfiles.Count > 0;
            Color pillColExp = _cloudBusy
                ? DarkTheme.AccentCyan
                : (hasCloudItems ? DarkTheme.AccentGreen : (optedIn ? DarkTheme.AccentCyan : DarkTheme.TextMuted));
            string pillTextExp = _cloudBusy
                ? "SYNCING..."
                : (hasCloudItems
                    ? string.Format(CultureInfo.InvariantCulture, "CLOUD SYNCED • {0} BACKUP{1}", _fetchedCloudProfiles.Count, _fetchedCloudProfiles.Count == 1 ? string.Empty : "S")
                    : (optedIn ? "OPT-IN ENABLED" : "LOCAL ONLY (OPT-IN OFF)"));

            Rectangle pillRect = new Rectangle(228, 13, 194, 22);
            using (SolidBrush pb = new SolidBrush(Color.FromArgb(32, pillColExp)))
            using (Pen pp = new Pen(Color.FromArgb(140, pillColExp), 1))
            {
                DarkTheme.FillRoundedRect(g, pb, pillRect, 11);
                DarkTheme.DrawRoundedRect(g, pp, pillRect, 11);
            }
            DarkTheme.DrawCenteredPillText(g, pillTextExp, _badgeFont, pillRect, pillColExp);

            string keyPrefix = (_snapshot != null && !string.IsNullOrEmpty(_snapshot.CloudVaultHashPrefix))
                ? ("Key: " + _snapshot.CloudVaultHashPrefix)
                : "Key: Local";
            TextRenderer.DrawText(g, keyPrefix, _monoFont, new Rectangle(428, 13, 110, 22), DarkTheme.AccentCyan, TextFormatFlags.Right | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix);

            TextRenderer.DrawText(
                g,
                "Free anonymous backup keyed to your Motherboard + CPU — survives Windows reinstalls, zero personal info, zero IP logging.",
                _smallFont,
                new Rectangle(16, 40, 522, 38),
                DarkTheme.TextSecondary,
                TextFormatFlags.Left | TextFormatFlags.Top | TextFormatFlags.WordBreak | TextFormatFlags.NoPrefix);
        }

        private void BuildTab3BiosAndHistory()
        {
            // Top-Left: Visual Vendor BIOS Breadcrumb Card (0..692, height 246)
            _biosBreadcrumbCard = new BiosBreadcrumbCard();
            _biosBreadcrumbCard.Location = new Point(0, 0);
            _biosBreadcrumbCard.Size = new Size(692, 246);
            _tab3Panel.Controls.Add(_biosBreadcrumbCard);

            _btnCopyBios = new PillButton();
            _btnCopyBios.Text = "Copy BIOS Values";
            _btnCopyBios.Font = _btnFont;
            _btnCopyBios.IsPrimary = true;
            _btnCopyBios.AccentColor = DarkTheme.AccentCyan;
            _btnCopyBios.Location = new Point(16, 198);
            _btnCopyBios.Size = new Size(176, 36);
            _btnCopyBios.Click += OnCopyBiosClicked;
            _biosBreadcrumbCard.Controls.Add(_btnCopyBios);

            _btnOpenOfflineReport = new PillButton();
            _btnOpenOfflineReport.Text = "Open HTML Report";
            _btnOpenOfflineReport.Font = _btnFont;
            _btnOpenOfflineReport.AccentColor = DarkTheme.AccentGreen;
            _btnOpenOfflineReport.Location = new Point(204, 198);
            _btnOpenOfflineReport.Size = new Size(178, 36);
            _btnOpenOfflineReport.Click += OnOpenOfflineReportClicked;
            _biosBreadcrumbCard.Controls.Add(_btnOpenOfflineReport);

            // Top-Right: Phone BIOS QR Code Card (706..1040 in Expert, 660..1040 full height in Simple)
            _qrCard = new DoubleBufferedPanel();
            _qrCard.Location = new Point(706, 0);
            _qrCard.Size = new Size(334, 246);
            _qrCard.Paint += PaintTab3QrCard;
            _tab3Panel.Controls.Add(_qrCard);

            _lblQrTitle = new Label();
            _lblQrTitle.UseMnemonic = false;
            _lblQrTitle.Text = "Phone BIOS Pocket QR";
            _lblQrTitle.Font = _sectionTitleFont;
            _lblQrTitle.ForeColor = DarkTheme.TextPrimary;
            _lblQrTitle.BackColor = Color.Transparent;
            _lblQrTitle.TextAlign = ContentAlignment.MiddleCenter;
            _lblQrTitle.Location = new Point(12, 8);
            _lblQrTitle.Size = new Size(310, 22);
            _qrCard.Controls.Add(_lblQrTitle);

            _lblQrSub = new Label();
            _lblQrSub.UseMnemonic = false;
            _lblQrSub.Text = "Scan before restarting to check off each core on your phone.";
            _lblQrSub.Font = _bodyFont;
            _lblQrSub.ForeColor = DarkTheme.TextSecondary;
            _lblQrSub.BackColor = Color.Transparent;
            _lblQrSub.TextAlign = ContentAlignment.TopCenter;
            _lblQrSub.Location = new Point(32, 78);
            _lblQrSub.Size = new Size(316, 44);
            _lblQrSub.Visible = false;
            _qrCard.Controls.Add(_lblQrSub);

            _qrDisplay = new QrDisplayControl();
            _qrDisplay.Location = new Point(92, 34);
            _qrDisplay.Size = new Size(150, 150);
            _qrCard.Controls.Add(_qrDisplay);

            _lblQrCaption = new Label();
            _lblQrCaption.UseMnemonic = false;
            _lblQrCaption.Text = "Scan to keep steps and values in BIOS";
            _lblQrCaption.Font = _smallFont;
            _lblQrCaption.ForeColor = DarkTheme.TextSecondary;
            _lblQrCaption.BackColor = Color.Transparent;
            _lblQrCaption.TextAlign = ContentAlignment.MiddleCenter;
            _lblQrCaption.Location = new Point(12, 187);
            _lblQrCaption.Size = new Size(310, 20);
            _qrCard.Controls.Add(_lblQrCaption);

            _btnCopyQrUrl = new PillButton();
            _btnCopyQrUrl.Text = "Copy Phone Link";
            _btnCopyQrUrl.Font = _smallFont;
            _btnCopyQrUrl.AccentColor = DarkTheme.AccentCyan;
            _btnCopyQrUrl.Location = new Point(67, 210);
            _btnCopyQrUrl.Size = new Size(200, 27);
            _btnCopyQrUrl.Click += delegate
            {
                if (!string.IsNullOrEmpty(_currentQrPayload))
                {
                    CopyToClipboardSafe(_currentQrPayload);
                    _btnCopyQrUrl.ShowTransientFeedback("✓ Copied Link!", DarkTheme.AccentGreen, 1600);
                    SetStatusMessage("Copied Phone BIOS link to clipboard.", DarkTheme.AccentGreen);
                }
            };
            _qrCard.Controls.Add(_btnCopyQrUrl);

            // Expert Top Section Switcher Bar (y = 0..34)
            _lblTab3BottomTitle = new Label();
            _lblTab3BottomTitle.UseMnemonic = false;
            _lblTab3BottomTitle.Text = "Platform Health & BIOS";
            _lblTab3BottomTitle.Font = _sectionTitleFont;
            _lblTab3BottomTitle.ForeColor = DarkTheme.TextPrimary;
            _lblTab3BottomTitle.BackColor = Color.Transparent;
            _lblTab3BottomTitle.TextAlign = ContentAlignment.MiddleLeft;
            _lblTab3BottomTitle.Location = new Point(2, 2);
            _lblTab3BottomTitle.Size = new Size(208, 28);
            _tab3Panel.Controls.Add(_lblTab3BottomTitle);

            _lblTab3BottomHw = new Label();
            _lblTab3BottomHw.UseMnemonic = false;
            _lblTab3BottomHw.AutoEllipsis = true;
            _lblTab3BottomHw.Text = string.Empty;
            _lblTab3BottomHw.Font = _badgeFont;
            _lblTab3BottomHw.ForeColor = DarkTheme.TextSecondary;
            _lblTab3BottomHw.BackColor = Color.Transparent;
            _lblTab3BottomHw.TextAlign = ContentAlignment.MiddleLeft;
            _lblTab3BottomHw.Location = new Point(214, 4);
            _lblTab3BottomHw.Size = new Size(366, 24);
            _tab3Panel.Controls.Add(_lblTab3BottomHw);

            _btnVerifyRamImc = new PillButton();
            _btnVerifyRamImc.Text = "Test RAM & IMC (5m)";
            _btnVerifyRamImc.Font = _smallFont;
            _btnVerifyRamImc.AccentColor = DarkTheme.AccentGreen;
            _btnVerifyRamImc.CornerRadius = 6;
            _btnVerifyRamImc.Location = new Point(588, 2);
            _btnVerifyRamImc.Size = new Size(160, 30);
            _btnVerifyRamImc.Visible = false;
            _btnVerifyRamImc.Click += OnVerifyRamImcClicked;
            _tab3Panel.Controls.Add(_btnVerifyRamImc);

            _btnTab3ShowUnlocks = new PillButton();
            _btnTab3ShowUnlocks.Text = "Platform & BIOS";
            _btnTab3ShowUnlocks.Font = _smallFont;
            _btnTab3ShowUnlocks.AccentColor = DarkTheme.AccentCyan;
            _btnTab3ShowUnlocks.Selected = true;
            _btnTab3ShowUnlocks.CornerRadius = 6;
            _btnTab3ShowUnlocks.Location = new Point(756, 2);
            _btnTab3ShowUnlocks.Size = new Size(148, 30);
            _btnTab3ShowUnlocks.Click += delegate { SetTab3BottomMode(false); };
            _tab3Panel.Controls.Add(_btnTab3ShowUnlocks);

            _btnTab3ShowHistory = new PillButton();
            _btnTab3ShowHistory.Text = "Tune History";
            _btnTab3ShowHistory.Font = _smallFont;
            _btnTab3ShowHistory.AccentColor = DarkTheme.AccentPurple;
            _btnTab3ShowHistory.Selected = false;
            _btnTab3ShowHistory.CornerRadius = 6;
            _btnTab3ShowHistory.Location = new Point(912, 2);
            _btnTab3ShowHistory.Size = new Size(128, 30);
            _btnTab3ShowHistory.Click += delegate { SetTab3BottomMode(true); };
            _tab3Panel.Controls.Add(_btnTab3ShowHistory);

            // Expert Left Column (0, 42, 648, 534): AM5 Hardware Check; History full-width (0, 42, 1040, 534)
            _am5UnlocksControl = new Am5UnlocksControl();
            _am5UnlocksControl.Location = new Point(0, 42);
            _am5UnlocksControl.Size = new Size(648, 534);
            _am5UnlocksControl.UnlockActionRequested += OnAm5UnlockActionRequested;
            _tab3Panel.Controls.Add(_am5UnlocksControl);

            _historyControl = new TuneHistoryControl();
            _historyControl.Location = new Point(0, 42);
            _historyControl.Size = new Size(1040, 534);
            _historyControl.Visible = false;
            _historyControl.CopyBiosClicked += OnCopyHistoryBiosClicked;
            _historyControl.ViewHistoryClicked += OnViewHistoryEntryClicked;
            _tab3Panel.Controls.Add(_historyControl);
        }

        private void PaintTab3Panel(object sender, PaintEventArgs e)
        {
            if (IsExpertMode()) return;
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;

            // Center "OR" bridge between left BIOS card (0..604) and right Phone QR card (664..1040)
            using (Pen linePen = new Pen(DarkTheme.BorderBright, 1.0f))
            {
                g.DrawLine(linePen, 634, 48, 634, 262);
                g.DrawLine(linePen, 634, 314, 634, 528);
            }
            Rectangle orMedallion = new Rectangle(615, 269, 38, 38);
            using (SolidBrush orb = new SolidBrush(DarkTheme.BgElevated))
            using (Pen orp = new Pen(Color.FromArgb(140, DarkTheme.AccentCyan), 1.5f))
            {
                g.FillEllipse(orb, orMedallion);
                g.DrawEllipse(orp, orMedallion);
            }
            DarkTheme.DrawCenteredPillText(g, "OR", _btnFont, orMedallion, DarkTheme.TextPrimary);
        }

        private void PaintTab3QrCard(object sender, PaintEventArgs e)
        {
            Control c = (Control)sender;
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            bool simple = !IsExpertMode();
            int radius = simple ? 14 : 10;
            Color bdCol = simple ? Color.FromArgb(95, DarkTheme.AccentGreen) : DarkTheme.Border;
            Rectangle r = new Rectangle(0, 0, c.Width - 1, c.Height - 1);
            using (SolidBrush bg = new SolidBrush(DarkTheme.BgCard))
            using (Pen bp = new Pen(bdCol, 1))
            {
                DarkTheme.FillRoundedRect(g, bg, r, radius);
                DarkTheme.DrawRoundedRect(g, bp, r, radius);
            }

            if (simple)
            {
                string opt2Text = "OPTION 2  •  PHONE CHECKLIST";
                Size opt2Sz = TextRenderer.MeasureText(g, opt2Text, _badgeFont, new Size(320, 22), TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding);
                int opt2W = Math.Min(c.Width - 36, Math.Max(180, opt2Sz.Width + 20));
                Rectangle opt2Rect = new Rectangle((c.Width - opt2W) / 2, 18, opt2W, 22);
                using (SolidBrush o2b = new SolidBrush(Color.FromArgb(28, DarkTheme.AccentGreen)))
                using (Pen o2p = new Pen(Color.FromArgb(140, DarkTheme.AccentGreen), 1))
                {
                    DarkTheme.FillRoundedRect(g, o2b, opt2Rect, 11);
                    DarkTheme.DrawRoundedRect(g, o2p, opt2Rect, 11);
                }
                DarkTheme.DrawCenteredPillText(g, opt2Text, _badgeFont, opt2Rect, DarkTheme.AccentGreen, TextFormatFlags.EndEllipsis);
            }
        }

        private void SetTab3BottomMode(bool showHistory)
        {
            _tab3ShowingHistory = showHistory;
            if (!IsExpertMode())
            {
                if (_am5UnlocksControl != null) _am5UnlocksControl.Visible = false;
                if (_historyControl != null) _historyControl.Visible = false;
                return;
            }
            if (_am5UnlocksControl != null) _am5UnlocksControl.Visible = !showHistory;
            if (_qrCard != null) _qrCard.Visible = !showHistory;
            if (_biosBreadcrumbCard != null) _biosBreadcrumbCard.Visible = !showHistory;
            if (_historyControl != null) _historyControl.Visible = showHistory;
            if (_btnTab3ShowUnlocks != null) _btnTab3ShowUnlocks.Selected = !showHistory;
            if (_btnTab3ShowHistory != null) _btnTab3ShowHistory.Selected = showHistory;
            if (_lblTab3BottomTitle != null)
            {
                _lblTab3BottomTitle.Text = showHistory ? "Completed Tune History" : "Platform Health & BIOS";
            }
        }

        public void RefreshData(bool resetPendingEdits)
        {
            _snapshot = StateService.LoadSnapshot(_repoRoot, _stateDirOverride, _allowSampleFallback);
            _uiPrefs = StateService.LoadUiPreferences(_snapshot.StateDir);

            if (resetPendingEdits)
            {
                _pendingSafetyAddCo = _snapshot.State.UserSafetyAddCo;
                _previewStockZero = false;
                _previewBclkUserAdjusted = false;
                _previewBclkMhz = ResolveLiveBclkForPreview();
                _pendingCoreAdjust.Clear();
                for (int i = 0; i < _snapshot.State.Cores.Count; i++)
                {
                    CoreRecord c = _snapshot.State.Cores[i];
                    _pendingCoreAdjust[c.LogicalCore] = c.UserAdjustCo;
                }
                if (IsInterruptedResumableState())
                {
                    _selectedTuneProfile = _snapshot.State.ProfileName;
                    _resumeInterruptedMode = true;
                    _deepenMode = false;
                }
                else if (HasExistingMatchingCompletedTune())
                {
                    int curRank;
                    string nextProf;
                    bool canDeepen = CanWizardDeepenExistingTune(out curRank, out nextProf);
                    if (canDeepen)
                    {
                        _selectedTuneProfile = nextProf;
                        _deepenMode = true;
                        _resumeInterruptedMode = false;
                    }
                    else if (curRank >= 4)
                    {
                        _selectedTuneProfile = "FullWeek";
                        _deepenMode = !IsExpertMode();
                        _resumeInterruptedMode = false;
                    }
                    else
                    {
                        _selectedTuneProfile = string.IsNullOrEmpty(_snapshot.NextRecommendedProfile) ? "Standard" : _snapshot.NextRecommendedProfile;
                        _resumeInterruptedMode = false;
                        _deepenMode = false;
                    }
                }
                else
                {
                    _selectedTuneProfile = _snapshot.NextRecommendedProfile;
                    _resumeInterruptedMode = false;
                    _deepenMode = _snapshot.CanDeepenRecommended && _snapshot.CpuMatch.Matches;
                }
            }

            double gpuRunPct = 0.0;
            string gpuRunBadge = string.Empty;
            _isGpuRunActive = _snapshot != null && GpuStateService.TryGetActiveGpuRunBadge(_snapshot.StateDir, out gpuRunPct, out gpuRunBadge);
            _gpuRunBadgeText = _isGpuRunActive ? gpuRunBadge : string.Empty;

            BindSnapshotToUi();
            if (_tabGpuPanel != null && _snapshot != null)
            {
                _tabGpuPanel.SetDataDirs(_snapshot.StateDir, _snapshot.ProfilesDir, _snapshot.LogsDir);
                if (_activeTab == 4 || resetPendingEdits || _isGpuRunActive)
                {
                    _tabGpuPanel.RefreshFromDiskAndHardwareAsync(_activeTab == 4 && !_allowSampleFallback);
                }
            }
            TriggerUsbDriveScanAsync();
            TryAutoSyncLoadedStateSiliconLotteryAsync();

            EventHandler<AppSnapshot> handler = SnapshotRefreshed;
            if (handler != null)
            {
                handler(this, _snapshot);
            }
        }

        private void BindSnapshotToUi()
        {
            if (_snapshot == null) return;
            if (_snapshot.AdvisorReport == null)
            {
                _snapshot.AdvisorReport = HardwareAdvisor.BuildReport(_snapshot, _uiPrefs, false);
            }

            string nextTitle = StateService.BuildMainWindowTitle(_snapshot);
            if (!_snapshot.IsRunActive && _isGpuRunActive && !string.IsNullOrEmpty(_gpuRunBadgeText))
            {
                nextTitle = nextTitle + " — " + _gpuRunBadgeText;
            }
            if (!string.Equals(Text, nextTitle, StringComparison.Ordinal))
            {
                Text = nextTitle;
            }
            _headerPanel.Invalidate();

            bool stateIsCompleted = _snapshot.State.HasState &&
                string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);

            HardwareAdvisorReport adv = _snapshot.AdvisorReport;
            bool needsAnyBios = adv != null && adv.NeedsAnyBiosChange;
            bool ramNeedsFix = HasRamExpoBiosFixNeeded(adv);
            if (_btnSetupGuide != null)
            {
                if (IsCpuUpgradeWizardMode())
                {
                    _btnSetupGuide.ShowAlertDot = true;
                    _btnSetupGuide.Text = "New CPU Setup";
                    _btnSetupGuide.Location = new Point(360, 17);
                    _btnSetupGuide.Size = new Size(140, 30);
                }
                else if (needsAnyBios)
                {
                    _btnSetupGuide.ShowAlertDot = true;
                    _btnSetupGuide.Text = ramNeedsFix
                        ? "Fix RAM in BIOS"
                        : string.Format(CultureInfo.InvariantCulture, "Fix BIOS ({0})", adv.NeedsBiosChangeCount);
                    _btnSetupGuide.Location = new Point(358, 17);
                    _btnSetupGuide.Size = new Size(144, 30);
                }
                else
                {
                    bool showSetupAlert = (!stateIsCompleted && !_snapshot.State.IsSampleShowcase) ||
                        (_snapshot.State.HasState && !_snapshot.CpuMatch.Matches);
                    _btnSetupGuide.ShowAlertDot = showSetupAlert;
                    _btnSetupGuide.Text = "Setup Guide";
                    _btnSetupGuide.Location = new Point(374, 17);
                    _btnSetupGuide.Size = new Size(122, 30);
                }
                _btnSetupGuide.Selected = _isGuidedSetupVisible;
            }

            ApplyExperienceModeToUi();

            // Nav context text (check Crash Hold, Aborted & CPU Changed before Active)
            if (_snapshot.HealthState == TrayHealthState.WarningCrashHold)
            {
                _lblNavContext.Text = "Startup: Post-Crash Hold (CO=0)";
                _lblNavContext.ForeColor = DarkTheme.AccentRed;
            }
            else if (_snapshot.HealthState == TrayHealthState.Aborted)
            {
                _lblNavContext.Text = "Last Run Aborted (CO=0 Safe)";
                _lblNavContext.ForeColor = DarkTheme.AccentRed;
            }
            else if (_snapshot.HealthState == TrayHealthState.CpuChanged)
            {
                _lblNavContext.Text = "Startup: Paused (New CPU)";
                _lblNavContext.ForeColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.BootMeta.Installed && !_snapshot.TaskManagerStartupApproved)
            {
                _lblNavContext.Text = "Startup: Paused in Task Mgr";
                _lblNavContext.ForeColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.BootMeta.Installed && string.Equals(_snapshot.BootMeta.LastGuardStatus, "BCLK_DRIFT_HOLD", StringComparison.OrdinalIgnoreCase))
            {
                _lblNavContext.Text = "Startup: Held at CO=0 (BCLK Drift)";
                _lblNavContext.ForeColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.StartupAutoApplyEffective)
            {
                _lblNavContext.Text = "Startup: Active (Auto-Apply)";
                _lblNavContext.ForeColor = DarkTheme.AccentGreen;
            }
            else
            {
                _lblNavContext.Text = "Startup Auto-Apply: Off";
                _lblNavContext.ForeColor = DarkTheme.TextSecondary;
            }

            // Tab 0 Hero Cards + Matrix + Fresh Install Banner
            UpdateTransientBannerLayout();
            UpdateFreshInstallBannerVisibility();
            UpdateCurvePreviewUi();

            // Startup toggle switch, Quick Save, Reset to Stock, & Crash button
            bool isCpuMismatchUi = StateService.IsCpuMismatchWithSavedState(_snapshot);
            bool canToggleStartup = !isCpuMismatchUi && (_snapshot.HasApplyScript || _snapshot.State.IsSampleShowcase || _snapshot.StartupAutoApplyEffective || StateService.HasCompletedVerifiedState(_snapshot));
            _btnToggleStartup.ShowToggleSwitch = true;
            _btnToggleStartup.Text = "Apply on Startup";
            _btnToggleStartup.IsPrimary = false;
            _btnToggleStartup.Selected = !isCpuMismatchUi && _snapshot.StartupAutoApplyEffective;
            _btnToggleStartup.AccentColor = (!isCpuMismatchUi && _snapshot.StartupAutoApplyEffective) ? DarkTheme.AccentGreen : DarkTheme.AccentCyan;
            _btnToggleStartup.Enabled = canToggleStartup;

            bool canSaveCurrent = !isCpuMismatchUi && (_snapshot.State.IsSampleShowcase || stateIsCompleted) && _snapshot.State.Cores.Count > 0;
            _btnQuickSaveProfile.Enabled = canSaveCurrent;
            _btnResetWindows.Enabled = true;

            bool showCrashBtn = !isCpuMismatchUi && StateService.IsCrashHoldActive(_snapshot);
            _btnReviewCrash.Visible = showCrashBtn;
            _lblFooterStatus.Location = showCrashBtn ? new Point(910, 532) : new Point(704, 532);
            _lblFooterStatus.Size = showCrashBtn ? new Size(130, 42) : new Size(336, 42);
            UpdateFooterHelperStatus();

            // Guided Setup Onboarding view
            BindOnboardingUi();

            // Tab 1 Tune
            BindTab1();

            // Tab 2 Profiles
            BindTab2ProfilesAndCloud();

            // Tab 3 BIOS & Unlocks
            BindTab3BiosAndHistory();
        }

        private void UpdateCurvePreviewUi()
        {
            if (_snapshot == null) return;
            UndervoltyState st = _snapshot.State;

            bool isCpuMismatch = StateService.IsCpuMismatchWithSavedState(_snapshot);
            bool isCompleted = !isCpuMismatch && st.HasState && string.Equals(st.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
            bool isAborted = !isCpuMismatch && st.HasState && st.Status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase);
            bool isPausedOnLogon = !isCpuMismatch && st.HasState &&
                string.Equals(st.Status, "PAUSED", StringComparison.OrdinalIgnoreCase) &&
                string.Equals(st.PauseReason, "USER_LOGGED_IN", StringComparison.OrdinalIgnoreCase);

            int[] dialVals = new int[] { 0, 1, 2, 3, 5 };
            bool canDialOffsets = !isCpuMismatch && (isCompleted || st.IsSampleShowcase) && st.Cores.Count > 0;
            for (int i = 0; i < _dialButtons.Length; i++)
            {
                _dialButtons[i].Selected = (canDialOffsets && !_previewStockZero && _pendingSafetyAddCo == dialVals[i]);
                _dialButtons[i].Enabled = canDialOffsets;
            }
            _btnDialStock.Selected = !isCpuMismatch && _previewStockZero;
            _btnDialStock.Enabled = !isCpuMismatch && (st.HasState || st.IsSampleShowcase);
            if (_btnResetNudges != null) _btnResetNudges.Enabled = canDialOffsets;

            HardwareAdvisorReport adv = _snapshot.AdvisorReport;
            bool expert = IsExpertMode();
            bool showPptUnlock = expert && (adv != null && adv.HasThermalPptCap && (isCompleted || st.IsSampleShowcase));
            bool pptBypassed = (adv != null && adv.HasThermalPptCap) && ((_uiPrefs != null && _uiPrefs.IgnoreThermalPptCapOnApply) || adv.ThermalPptCapBypassed);
            if (_btnPptUnlock != null)
            {
                _btnPptUnlock.Visible = showPptUnlock;
                if (expert)
                {
                    if (showPptUnlock)
                    {
                        int capW = adv.ThermalPptCapW > 0 ? adv.ThermalPptCapW : (st.PboEnvelope.Ppt.HasValue ? st.PboEnvelope.Ppt.Value : 73);
                        if (pptBypassed)
                        {
                            _btnPptUnlock.Text = "✓ PPT: Auto (Full Board)";
                            _btnPptUnlock.AccentColor = DarkTheme.AccentGreen;
                            _btnPptUnlock.Selected = true;
                        }
                        else
                        {
                            _btnPptUnlock.Text = string.Format(CultureInfo.InvariantCulture, "PPT: {0}W Cap → Unlock Auto", capW);
                            _btnPptUnlock.AccentColor = DarkTheme.AccentAmber;
                            _btnPptUnlock.Selected = true;
                        }

                        int[] cw = new int[] { 76, 48, 76, 48, 48 };
                        int dx = 248;
                        for (int i = 0; i < _dialButtons.Length; i++)
                        {
                            _dialButtons[i].Location = new Point(dx, 17);
                            _dialButtons[i].Size = new Size(cw[i], 36);
                            dx += cw[i] + 5;
                        }
                        _btnDialStock.Text = "Stock 0";
                        _btnDialStock.Location = new Point(dx + 1, 17);
                        _btnDialStock.Size = new Size(104, 36);
                        dx += 110;
                        _btnResetNudges.Text = "Reset";
                        _btnResetNudges.Location = new Point(dx, 17);
                        _btnResetNudges.Size = new Size(76, 36);
                        dx += 84;
                        _btnPptUnlock.Location = new Point(dx, 17);
                        _btnPptUnlock.Size = new Size(1026 - dx, 36);
                    }
                    else
                    {
                        int[] nw = new int[] { 88, 60, 90, 60, 60 };
                        int dx = 370;
                        for (int i = 0; i < _dialButtons.Length; i++)
                        {
                            _dialButtons[i].Location = new Point(dx, 17);
                            _dialButtons[i].Size = new Size(nw[i], 36);
                            dx += nw[i] + 8;
                        }
                        _btnDialStock.Text = "Stock 0 (Pause)";
                        _btnDialStock.Location = new Point(dx + 4, 17);
                        _btnDialStock.Size = new Size(134, 36);
                        dx += 146;
                        _btnResetNudges.Text = "Reset Nudges";
                        _btnResetNudges.Location = new Point(dx + 2, 17);
                        _btnResetNudges.Size = new Size(108, 36);
                    }
                }
            }

            if (!expert && _btnSimpleMakeSafer != null && _btnSimpleResetSafe != null)
            {
                bool hasCoreAdjust = false;
                if (st.Cores != null)
                {
                    for (int i = 0; i < st.Cores.Count; i++)
                    {
                        CoreRecord cr = st.Cores[i];
                        int adj = _pendingCoreAdjust.ContainsKey(cr.LogicalCore) ? _pendingCoreAdjust[cr.LogicalCore] : cr.UserAdjustCo;
                        if (adj != 0)
                        {
                            hasCoreAdjust = true;
                            break;
                        }
                    }
                }
                bool isAdjusted = _previewStockZero || _pendingSafetyAddCo > 0 || hasCoreAdjust;
                bool showSimpleReset = isAdjusted && canDialOffsets;
                _btnSimpleMakeSafer.Visible = true;
                _btnSimpleMakeSafer.Enabled = canDialOffsets;
                _btnSimpleResetSafe.Visible = showSimpleReset;
                _btnSimpleResetSafe.Enabled = canDialOffsets;
                _btnSimpleMakeSafer.Location = new Point(showSimpleReset ? 696 : 788, 11);
            }
            if (_dialCard != null) _dialCard.Invalidate();

            // Hero Card 1: Curve Offset / Your Undervolt
            if (isCpuMismatch)
            {
                _heroCoAvg.ValueText = "Stock CO = 0";
                _heroCoAvg.SubText = "New CPU — not tuned yet";
                _heroCoAvg.AccentColor = DarkTheme.AccentAmber;
            }
            else if (isAborted)
            {
                _heroCoAvg.ValueText = "Aborted (CO=0)";
                _heroCoAvg.SubText = string.Equals(st.AbortCategory, "ECLK_FREQUENCY_CEILING", StringComparison.OrdinalIgnoreCase)
                    ? string.Format(CultureInfo.InvariantCulture, "eCLK {0:F1} MHz ceiling — stock CO=0", st.Hardware.BclkMhz)
                    : "No verified CO — held at stock 0";
                _heroCoAvg.AccentColor = DarkTheme.AccentRed;
            }
            else if (st.Cores.Count > 0 && (isCompleted || st.IsSampleShowcase))
            {
                double effSum = 0.0;
                double baseSum = 0.0;
                for (int i = 0; i < st.Cores.Count; i++)
                {
                    CoreRecord c = st.Cores[i];
                    int adj = _pendingCoreAdjust.ContainsKey(c.LogicalCore) ? _pendingCoreAdjust[c.LogicalCore] : c.UserAdjustCo;
                    int eff = _previewStockZero ? 0 : StateService.ResolveEffectiveCo(c.DiscoveredFinalCo, _pendingSafetyAddCo, adj);
                    effSum += eff;
                    baseSum += c.DiscoveredFinalCo;
                }
                double effAvg = effSum / st.Cores.Count;
                double baseAvg = baseSum / st.Cores.Count;
                _heroCoAvg.ValueText = _previewStockZero
                    ? "Stock CO = 0"
                    : string.Format(CultureInfo.InvariantCulture, "{0:F1} CO", effAvg);
                if (_previewStockZero)
                {
                    _heroCoAvg.SubText = "Preview: all cores paused at stock";
                }
                else if (expert)
                {
                    bool hasCsSub = st.CurveShaperTuned && !string.IsNullOrEmpty(st.CurveShaperSpec);
                    _heroCoAvg.SubText = hasCsSub
                        ? string.Format(CultureInfo.InvariantCulture, "Base {0:F1} • +{1} • {2}C • +CS", baseAvg, _pendingSafetyAddCo, st.Cores.Count)
                        : string.Format(CultureInfo.InvariantCulture, "Base {0:F1} • Safety +{1} • {2}C", baseAvg, _pendingSafetyAddCo, st.Cores.Count);
                }
                else
                {
                    _heroCoAvg.SubText = _pendingSafetyAddCo > 0
                        ? string.Format(CultureInfo.InvariantCulture, "{0} cores tuned • +{1} safer", st.Cores.Count, _pendingSafetyAddCo)
                        : string.Format(CultureInfo.InvariantCulture, "{0} cores individually tuned", st.Cores.Count);
                }
                _heroCoAvg.AccentColor = _previewStockZero ? DarkTheme.AccentAmber : DarkTheme.AccentCyan;
            }
            else if (isPausedOnLogon)
            {
                _heroCoAvg.ValueText = "Paused (CO=0)";
                _heroCoAvg.SubText = "Paused on logon — open Tune to resume";
                _heroCoAvg.AccentColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.IsRunActive && StateService.IsRapidCooldownStage(StateService.ResolveDisplayStageLabel(_snapshot)))
            {
                _heroCoAvg.ValueText = "Cooldown (CO=0)";
                _heroCoAvg.SubText = "Crash cooldown — safely held at CO=0";
                _heroCoAvg.AccentColor = DarkTheme.AccentAmber;
            }
            else if (st.HasState)
            {
                _heroCoAvg.ValueText = "In Progress";
                _heroCoAvg.SubText = string.Format(CultureInfo.InvariantCulture, "Status: {0} • Verifying cores", st.Status);
                _heroCoAvg.AccentColor = DarkTheme.AccentAmber;
            }
            else
            {
                _heroCoAvg.ValueText = "No Tune";
                _heroCoAvg.SubText = "Start a Quick or Standard run";
                _heroCoAvg.AccentColor = DarkTheme.TextMuted;
            }

            // Hero Card 2: Startup Auto-Apply / Windows Startup
            if (isCpuMismatch || _snapshot.HealthState == TrayHealthState.CpuChanged)
            {
                _heroStartup.ValueText = "Paused (New CPU)";
                _heroStartup.SubText = "Old profile safely disabled";
                _heroStartup.AccentColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.HealthState == TrayHealthState.WarningCrashHold)
            {
                _heroStartup.ValueText = "Crash Hold";
                _heroStartup.SubText = "Held at CO=0 — review recovery";
                _heroStartup.AccentColor = DarkTheme.AccentRed;
            }
            else if (_snapshot.HealthState == TrayHealthState.Aborted)
            {
                _heroStartup.ValueText = "Run Aborted";
                _heroStartup.SubText = "Load a profile or re-tune";
                _heroStartup.AccentColor = DarkTheme.AccentRed;
            }
            else if (_snapshot.BootMeta.Installed && !_snapshot.TaskManagerStartupApproved)
            {
                _heroStartup.ValueText = "TM Paused";
                _heroStartup.SubText = "Disabled in Task Manager Startup";
                _heroStartup.AccentColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.BootMeta.Installed && string.Equals(_snapshot.BootMeta.LastGuardStatus, "BCLK_DRIFT_HOLD", StringComparison.OrdinalIgnoreCase))
            {
                _heroStartup.ValueText = "BCLK Hold";
                _heroStartup.SubText = "BCLK changed — held at CO=0";
                _heroStartup.AccentColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.StartupAutoApplyEffective)
            {
                _heroStartup.ValueText = expert ? "Guarded" : "Active";
                string ver = !string.IsNullOrEmpty(_snapshot.BootMeta.LastVerifiedStableUtc)
                    ? "Verified " + StateService.FormatShortUtc(_snapshot.BootMeta.LastVerifiedStableUtc)
                    : (expert ? "Anti-bootloop & crash guard active" : "Auto-applies safely on boot");
                _heroStartup.SubText = ver;
                _heroStartup.AccentColor = DarkTheme.AccentGreen;
            }
            else
            {
                bool hasTuneReady = _snapshot.HasApplyScript || st.IsSampleShowcase;
                _heroStartup.ValueText = hasTuneReady ? "Manual" : "Not Armed";
                _heroStartup.SubText = hasTuneReady
                    ? "Enable Auto-Apply or enter in BIOS"
                    : "Unlocks after first completed tune";
                _heroStartup.AccentColor = DarkTheme.TextSecondary;
            }

            // Hero Card 3: Power & Temps
            if (isCpuMismatch)
            {
                bool liveIsX3d = _snapshot.LiveCpu != null && _snapshot.LiveCpu.IsX3d;
                _heroThermal.ValueText = liveIsX3d ? "90°C Cap" : "92°C Cap";
                _heroThermal.SubText = liveIsX3d ? "V-Cache Guard • Stock CO=0" : "AM5 Watchdog • Stock CO=0";
                _heroThermal.AccentColor = DarkTheme.AccentPurple;
            }
            else
            {
                _heroThermal.ValueText = string.Format(CultureInfo.InvariantCulture, "{0:F0}°C Cap", st.Hardware.EffectiveMaxTempC);
                if (pptBypassed)
                {
                    _heroThermal.SubText = "PPT: Auto (Full Board) • Cap Unlocked";
                    _heroThermal.AccentColor = DarkTheme.AccentGreen;
                }
                else if (st.PboEnvelope.Ppt.HasValue && st.PboEnvelope.Ppt.Value > 0)
                {
                    int tdcVal = st.PboEnvelope.Tdc.HasValue ? st.PboEnvelope.Tdc.Value : 0;
                    int edcVal = st.PboEnvelope.Edc.HasValue ? st.PboEnvelope.Edc.Value : 0;
                    if (showPptUnlock)
                    {
                        _heroThermal.SubText = IsExpertMode()
                            ? string.Format(CultureInfo.InvariantCulture, "Thermal Cap: {0}W PPT • Auto TDC/EDC", st.PboEnvelope.Ppt.Value)
                            : string.Format(CultureInfo.InvariantCulture, "Thermal Cap: {0}W Limit • Auto Board", st.PboEnvelope.Ppt.Value);
                    }
                    else if (tdcVal <= 0 && edcVal <= 0)
                    {
                        _heroThermal.SubText = IsExpertMode()
                            ? string.Format(CultureInfo.InvariantCulture, "{0} • {1}W PPT • Auto TDC/EDC", st.PboEnvelope.Mode, st.PboEnvelope.Ppt.Value)
                            : string.Format(CultureInfo.InvariantCulture, "{0} • {1}W Limit • Auto Board", st.PboEnvelope.Mode, st.PboEnvelope.Ppt.Value);
                    }
                    else
                    {
                        _heroThermal.SubText = string.Format(
                            CultureInfo.InvariantCulture,
                            "{0} • {1}W / {2} / {3}",
                            st.PboEnvelope.Mode,
                            st.PboEnvelope.Ppt.Value,
                            tdcVal > 0 ? (tdcVal.ToString(CultureInfo.InvariantCulture) + "A") : "Auto",
                            edcVal > 0 ? (edcVal.ToString(CultureInfo.InvariantCulture) + "A") : "Auto");
                    }
                    _heroThermal.AccentColor = showPptUnlock ? DarkTheme.AccentAmber : DarkTheme.AccentPurple;
                }
                else
                {
                    _heroThermal.SubText = string.Format(CultureInfo.InvariantCulture, "PBO: {0} • {1}", st.PboEnvelope.Mode, st.Hardware.IsX3d ? "V-Cache Guard" : "AM5 Watchdog");
                    _heroThermal.AccentColor = DarkTheme.AccentPurple;
                }
            }

            // Hero Card 4: Stability
            if (isCpuMismatch)
            {
                _heroProfile.ValueText = "New CPU";
                _heroProfile.SubText = "Old tunes saved in Profiles";
                _heroProfile.AccentColor = DarkTheme.AccentCyan;
            }
            else
            {
                _heroProfile.ValueText = string.IsNullOrEmpty(st.ProfileName) ? "Ready" : st.ProfileName;
                _heroProfile.AccentColor = DarkTheme.AccentAmber;
                bool isEclkProfile = st.SiliconLottery.IsEclkOverclock || (st.Hardware.BclkMhz > 100.5 && isCompleted);
                if (isEclkProfile)
                {
                    double displayBclk = (st.SiliconLottery.BclkMhz.HasValue && st.SiliconLottery.BclkMhz.Value >= 95.0)
                        ? st.SiliconLottery.BclkMhz.Value
                        : st.Hardware.BclkMhz;
                    if (st.Hardware.TruePeakFmaxMhz > 0)
                    {
                        _heroProfile.SubText = string.Format(
                            CultureInfo.InvariantCulture,
                            "eCLK {0:F1} MHz • {1} MHz • {2:F2}h",
                            displayBclk,
                            st.Hardware.TruePeakFmaxMhz,
                            st.SoakHours);
                    }
                    else if (!string.IsNullOrEmpty(st.SiliconLottery.Tier) &&
                             st.SiliconLottery.Tier.IndexOf("Bronze", StringComparison.OrdinalIgnoreCase) < 0)
                    {
                        _heroProfile.SubText = string.Format(
                            CultureInfo.InvariantCulture,
                            "{0} • {1:F2}h",
                            st.SiliconLottery.Tier,
                            st.SoakHours);
                    }
                    else
                    {
                        _heroProfile.SubText = string.Format(
                            CultureInfo.InvariantCulture,
                            "eCLK {0:F1} MHz • {1:F2}h soak",
                            displayBclk,
                            st.SoakHours);
                    }
                }
                else if (!string.IsNullOrEmpty(st.SiliconLottery.Tier) && st.SiliconLottery.TopPercent.HasValue)
                {
                    bool isLiveCohort = string.Equals(st.SiliconLottery.Source, "live-d1-cohort", StringComparison.OrdinalIgnoreCase) ||
                        !string.IsNullOrEmpty(st.SiliconLottery.TelemetrySyncedUtc);
                    bool isOfflinePrior = string.Equals(st.SiliconLottery.Source, "offline-am5-prior", StringComparison.OrdinalIgnoreCase);
                    string shortTier = st.SiliconLottery.Tier.Replace(" Silicon", string.Empty);
                    if (isLiveCohort)
                    {
                        string cohortTag = (st.SiliconLottery.SampleSize.HasValue && st.SiliconLottery.SampleSize.Value > 0)
                            ? string.Format(CultureInfo.InvariantCulture, "Live Global Cohort ({0})", st.SiliconLottery.SampleSize.Value)
                            : "Live Global Cohort";
                        _heroProfile.SubText = string.Format(
                            CultureInfo.InvariantCulture,
                            "{0} • Top {1:F0}% • {2}",
                            shortTier,
                            st.SiliconLottery.TopPercent.Value,
                            cohortTag);
                    }
                    else if (isOfflinePrior)
                    {
                        _heroProfile.SubText = string.Format(
                            CultureInfo.InvariantCulture,
                            "{0} • Top {1:F0}% • Offline AM5 Prior",
                            shortTier,
                            st.SiliconLottery.TopPercent.Value);
                    }
                    else
                    {
                        _heroProfile.SubText = string.Format(CultureInfo.InvariantCulture, "{0} • Top {1:F0}% • {2:F2}h soak", st.SiliconLottery.Tier, st.SiliconLottery.TopPercent.Value, st.SoakHours);
                    }
                }
                else if (st.HasState)
                {
                    _heroProfile.SubText = string.Format(CultureInfo.InvariantCulture, "Status: {0} • {1:F2}h soak", st.Status, st.SoakHours);
                }
                else
                {
                    _heroProfile.SubText = "Start in Tune tab";
                }
            }

            _heroCoAvg.Invalidate();
            _heroStartup.Invalidate();
            _heroThermal.Invalidate();
            _heroProfile.Invalidate();

            string activeProfBadge = string.Empty;
            if (!isCpuMismatch && !string.IsNullOrEmpty(_snapshot.ActiveSavedProfileName))
            {
                activeProfBadge = _snapshot.ActiveSavedProfileBclk.HasValue && Math.Abs(_snapshot.ActiveSavedProfileBclk.Value - 100.0) >= 0.05
                    ? string.Format(CultureInfo.InvariantCulture, "{0} • {1:F1} MHz", _snapshot.ActiveSavedProfileName, _snapshot.ActiveSavedProfileBclk.Value)
                    : _snapshot.ActiveSavedProfileName;
            }
            bool matrixStockZero = isCpuMismatch || _previewStockZero || isAborted || (!isCompleted && !st.IsSampleShowcase);
            _coreMatrix.SimpleMode = !IsExpertMode();
            if (isCpuMismatch)
            {
                bool liveMultiCcd = _snapshot.LiveCpu != null && _snapshot.LiveCpu.Ccds > 1;
                bool liveX3d = _snapshot.LiveCpu != null && _snapshot.LiveCpu.IsX3d;
                _coreMatrix.SetData(new List<CoreRecord>(), 0, _pendingCoreAdjust, liveMultiCcd, liveX3d, true, string.Empty);
            }
            else
            {
                _coreMatrix.SetData(st.Cores, _pendingSafetyAddCo, _pendingCoreAdjust, st.Hardware.Ccds > 1, st.Hardware.IsX3d, matrixStockZero, activeProfBadge);
            }

            bool hasPending = !isCpuMismatch && HasPendingCurveChanges();
            bool canApplyCurve = !isCpuMismatch && (_previewStockZero
                ? (st.HasState || st.IsSampleShowcase)
                : ((isCompleted || st.IsSampleShowcase) && st.Cores.Count > 0));
            bool startupActive = !isCpuMismatch && _snapshot != null && _snapshot.StartupAutoApplyEffective;

            if (isAborted && !_previewStockZero)
            {
                _btnApplyCurve.Text = "Aborted (Held at 0)";
                _btnApplyCurve.IsConfirmedLocked = false;
                _btnApplyCurve.IsPrimary = false;
                _btnApplyCurve.Selected = false;
                _btnApplyCurve.Enabled = false;
                _btnApplyCurve.AccentColor = DarkTheme.AccentRed;
            }
            else if (_previewStockZero)
            {
                _btnApplyCurve.Text = "Pause (Reset to 0)";
                _btnApplyCurve.IsConfirmedLocked = false;
                _btnApplyCurve.IsPrimary = true;
                _btnApplyCurve.Selected = false;
                _btnApplyCurve.Enabled = (st.HasState || st.IsSampleShowcase);
                _btnApplyCurve.AccentColor = DarkTheme.AccentAmber;
            }
            else if (!canApplyCurve)
            {
                _btnApplyCurve.Text = "Apply Undervolt";
                _btnApplyCurve.IsConfirmedLocked = false;
                _btnApplyCurve.IsPrimary = false;
                _btnApplyCurve.Selected = false;
                _btnApplyCurve.Enabled = false;
                _btnApplyCurve.AccentColor = DarkTheme.AccentCyan;
            }
            else if (hasPending)
            {
                _btnApplyCurve.Text = "Apply Changes";
                _btnApplyCurve.IsConfirmedLocked = false;
                _btnApplyCurve.IsPrimary = true;
                _btnApplyCurve.Selected = false;
                _btnApplyCurve.Enabled = true;
                _btnApplyCurve.AccentColor = DarkTheme.AccentCyan;
            }
            else if (startupActive || _appliedInCurrentSession)
            {
                _btnApplyCurve.Text = "✓ Applied";
                _btnApplyCurve.IsConfirmedLocked = true;
                _btnApplyCurve.IsPrimary = false;
                _btnApplyCurve.Selected = false;
                _btnApplyCurve.Enabled = true;
                _btnApplyCurve.AccentColor = DarkTheme.AccentGreen;
            }
            else
            {
                _btnApplyCurve.Text = "Apply Undervolt";
                _btnApplyCurve.IsConfirmedLocked = false;
                _btnApplyCurve.IsPrimary = true;
                _btnApplyCurve.Selected = false;
                _btnApplyCurve.Enabled = true;
                _btnApplyCurve.AccentColor = DarkTheme.AccentCyan;
            }
            UpdateFooterHelperStatus();
        }

        private void UpdateFooterHelperStatus()
        {
            if (_lblFooterStatus == null) return;
            if (_hasCustomActionStatus)
            {
                _lblFooterStatus.Text = _statusMessage;
                _lblFooterStatus.ForeColor = _statusMessageColor;
                return;
            }
            if (_snapshot == null || _snapshot.State == null)
            {
                _lblFooterStatus.Text = "Complete a tune first to unlock your undervolt.";
                _lblFooterStatus.ForeColor = DarkTheme.TextSecondary;
                return;
            }
            if (StateService.IsCpuMismatchWithSavedState(_snapshot) || IsCpuUpgradeWizardMode())
            {
                _lblFooterStatus.Text = "New CPU installed — click 'New CPU Setup' to check BIOS & start tuning.";
                _lblFooterStatus.ForeColor = DarkTheme.AccentAmber;
                return;
            }
            UndervoltyState st = _snapshot.State;
            bool isCompleted = st.HasState && string.Equals(st.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
            bool hasCurve = (isCompleted || st.IsSampleShowcase) && st.Cores.Count > 0;
            if (!hasCurve)
            {
                _lblFooterStatus.Text = "Complete a tune first to unlock your undervolt.";
                _lblFooterStatus.ForeColor = DarkTheme.TextSecondary;
            }
            else if (HasPendingCurveChanges())
            {
                _lblFooterStatus.Text = _previewStockZero
                    ? "Previewing stock CO = 0 — click Pause (Reset to 0) to apply."
                    : "Unsaved edits — click Apply Changes.";
                _lblFooterStatus.ForeColor = _previewStockZero ? DarkTheme.AccentAmber : DarkTheme.AccentCyan;
            }
            else if (_snapshot.StartupAutoApplyEffective)
            {
                _lblFooterStatus.Text = "Auto-applies safely every time Windows starts.";
                _lblFooterStatus.ForeColor = DarkTheme.AccentGreen;
            }
            else
            {
                _lblFooterStatus.Text = "Startup is Off — turn on Apply on Startup to keep.";
                _lblFooterStatus.ForeColor = DarkTheme.TextSecondary;
            }
        }

        private bool HasPendingCurveChanges()
        {
            if (_snapshot == null || _snapshot.State == null) return false;
            if (_previewStockZero) return true;
            if (_pendingSafetyAddCo != _snapshot.State.UserSafetyAddCo) return true;
            for (int i = 0; i < _snapshot.State.Cores.Count; i++)
            {
                CoreRecord c = _snapshot.State.Cores[i];
                int adj;
                if (_pendingCoreAdjust.TryGetValue(c.LogicalCore, out adj) && adj != c.UserAdjustCo)
                {
                    return true;
                }
            }
            return false;
        }

        private void OnCoreNudged(object sender, CoreNudgeEventArgs e)
        {
            _previewStockZero = false;
            _hasCustomActionStatus = false;
            int current = 0;
            if (!_pendingCoreAdjust.TryGetValue(e.LogicalCore, out current))
            {
                if (_snapshot != null && _snapshot.State != null)
                {
                    for (int i = 0; i < _snapshot.State.Cores.Count; i++)
                    {
                        if (_snapshot.State.Cores[i].LogicalCore == e.LogicalCore)
                        {
                            current = _snapshot.State.Cores[i].UserAdjustCo;
                            break;
                        }
                    }
                }
            }
            _pendingCoreAdjust[e.LogicalCore] = StateService.ClampCoreAdjust(current + e.Delta);
            UpdateCurvePreviewUi();
        }

        private void OnAm5UnlockActionRequested(object sender, UnlockActionEventArgs e)
        {
            if (e == null || string.IsNullOrEmpty(e.ActionKey)) return;
            if (string.Equals(e.ActionKey, "unlock_thermal_ppt", StringComparison.OrdinalIgnoreCase))
            {
                OnToggleThermalPptUnlockClicked(this, EventArgs.Empty);
            }
            else if (string.Equals(e.ActionKey, "open_game_mode", StringComparison.OrdinalIgnoreCase))
            {
                try
                {
                    System.Diagnostics.ProcessStartInfo psi = new System.Diagnostics.ProcessStartInfo("ms-settings:gaming-gamemode");
                    psi.UseShellExecute = true;
                    System.Diagnostics.Process.Start(psi);
                    SetStatusMessage("Opened Windows Game Mode settings.", DarkTheme.AccentCyan);
                }
                catch
                {
                    SetStatusMessage("Open Windows Settings -> Gaming -> Game Mode to enable.", DarkTheme.AccentAmber);
                }
            }
            else if (string.Equals(e.ActionKey, "open_bios_setup", StringComparison.OrdinalIgnoreCase))
            {
                SetWizardStep(2);
            }
        }

        private void OnToggleThermalPptUnlockClicked(object sender, EventArgs e)
        {
            if (_snapshot == null) return;
            if (_uiPrefs == null) _uiPrefs = new UiPreferences();
            bool nextIgnore = !_uiPrefs.IgnoreThermalPptCapOnApply;

            if (_snapshot.State != null && _snapshot.State.IsSampleShowcase)
            {
                _uiPrefs.IgnoreThermalPptCapOnApply = nextIgnore;
                _snapshot.AdvisorReport = HardwareAdvisor.BuildReport(_snapshot, _uiPrefs, false);
                BindSnapshotToUi();
                if (_btnPptUnlock != null)
                {
                    _btnPptUnlock.ShowTransientFeedback(nextIgnore ? "✓ Unlocked Auto" : "✓ Cap Restored", nextIgnore ? DarkTheme.AccentGreen : DarkTheme.AccentAmber, 1600);
                }
                SetStatusMessage(
                    nextIgnore
                        ? "Preview: Thermal PPT cap bypassed (full motherboard PPT)."
                        : "Preview: Thermal-stepped PPT cap restored.",
                    nextIgnore ? DarkTheme.AccentGreen : DarkTheme.AccentAmber);
                return;
            }

            AppSnapshot snap = _snapshot;
            SetStatusMessage(
                nextIgnore
                    ? "Unlocking full board PPT and syncing startup script (UAC)..."
                    : "Restoring thermal PPT cap and syncing startup script (UAC)...",
                DarkTheme.AccentCyan);
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool ok = StateService.SetIgnoreThermalPptCapAndApply(snap, nextIgnore, true, out err);
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (ok)
                            {
                                RefreshData(false);
                                NotifyUiPreferencesChanged();
                                if (_btnPptUnlock != null)
                                {
                                    _btnPptUnlock.ShowTransientFeedback(nextIgnore ? "✓ Unlocked Auto!" : "✓ Cap Restored", nextIgnore ? DarkTheme.AccentGreen : DarkTheme.AccentAmber, 2000);
                                }
                                SetStatusMessage(
                                    nextIgnore
                                        ? "Unlocked full board PPT (Auto) on live SMU & startup script."
                                        : "Restored thermal PPT cap on live SMU & startup script.",
                                    nextIgnore ? DarkTheme.AccentGreen : DarkTheme.AccentAmber);
                            }
                            else
                            {
                                RefreshData(false);
                                SetStatusMessage(string.IsNullOrEmpty(err) ? "Could not update PPT preference." : err, DarkTheme.AccentAmber);
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void OnApplyCurveClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || !_snapshot.State.HasState) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                SetStatusMessage("Sample preview active — run a tune first to apply to hardware.", DarkTheme.AccentAmber);
                return;
            }

            if (_previewStockZero)
            {
                RunElevatedActionAsync(
                    "-PauseAtStockNow",
                    "Pausing live CPU undervolt at stock CO = 0 (UAC)...",
                    null,
                    delegate
                    {
                        _appliedInCurrentSession = false;
                        SetStatusMessage("Paused live CPU undervolt at stock CO = 0 (profile kept).", DarkTheme.AccentAmber);
                        if (_btnApplyCurve != null)
                        {
                            _btnApplyCurve.ShowTransientFeedback("✓ Paused CO=0", DarkTheme.AccentAmber, 2200);
                        }
                    });
                return;
            }
            if (!string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                SetStatusMessage("Cannot apply undervolt: current run is not COMPLETED (CPU stays safely at CO = 0).", DarkTheme.AccentRed);
                return;
            }

            StringBuilder adjMap = new StringBuilder();
            for (int i = 0; i < _snapshot.State.Cores.Count; i++)
            {
                CoreRecord c = _snapshot.State.Cores[i];
                int adj = _pendingCoreAdjust.ContainsKey(c.LogicalCore) ? _pendingCoreAdjust[c.LogicalCore] : c.UserAdjustCo;
                if (adjMap.Length > 0) adjMap.Append(',');
                adjMap.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}", c.LogicalCore, adj);
            }

            AppSnapshot snap = _snapshot;
            int safetyToApply = _pendingSafetyAddCo;
            string adjMapStr = adjMap.ToString();
            string busyMsg = snap.StartupAutoApplyEffective
                ? "Applying undervolt to CPU & Apply on Startup guard (UAC)..."
                : "Applying undervolt to live CPU (UAC)...";
            SetStatusMessage(busyMsg, DarkTheme.AccentCyan);
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool ok = StateService.ApplyCurveToSilicon(snap, safetyToApply, adjMapStr, true, out err);
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (ok)
                            {
                                _appliedInCurrentSession = true;
                                RefreshData(true);
                                if (_tab0Panel != null) _tab0Panel.Invalidate(true);
                                bool startupOn = _snapshot != null && _snapshot.StartupAutoApplyEffective;
                                SetStatusMessage(
                                    startupOn
                                        ? "Undervolt applied to live CPU & Apply on Startup updated."
                                        : "Undervolt applied to live CPU (until reboot). Apply on Startup is Off.",
                                    DarkTheme.AccentGreen);
                                if (_btnApplyCurve != null)
                                {
                                    _btnApplyCurve.ShowTransientFeedback("✓ Applied!", DarkTheme.AccentGreen, 2200);
                                }
                            }
                            else
                            {
                                SetStatusMessage(string.IsNullOrEmpty(err) ? "Action did not complete." : err, DarkTheme.AccentAmber);
                                RefreshData(false);
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void BindTab1()
        {
            if (_snapshot == null) return;
            _tuneBannerOpensBiosGuide = false;
            bool cpuMismatch = _snapshot.State.HasState && !_snapshot.CpuMatch.Matches;
            if (_snapshot.IsRunActive && !string.IsNullOrEmpty(_tab1TransientBannerText))
            {
                _tab1TransientBannerText = null;
                StopAndDisposeTab1BannerTimer();
            }

            if (!_snapshot.IsRunActive && !string.IsNullOrEmpty(_tab1TransientBannerText))
            {
                _lblTuneBanner.Text = _tab1TransientBannerText;
                _lblTuneBanner.ForeColor = _tab1TransientBannerColor;
            }
            else if (cpuMismatch)
            {
                _lblTuneBanner.Text = IsExpertMode()
                    ? ("NEW CPU DETECTED: " + _snapshot.CpuMatch.Reason + " Deepen is disabled; launch a Fresh tune for this processor.")
                    : "New CPU detected — start a fresh tune below.";
                _lblTuneBanner.ForeColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.IsRunActive)
            {
                string activeProf = string.IsNullOrEmpty(_snapshot.ActiveRunProfile) ? _snapshot.State.ProfileName : _snapshot.ActiveRunProfile;
                if (string.IsNullOrEmpty(activeProf)) activeProf = "Custom";
                string activeStage = StateService.ResolveDisplayStageLabel(_snapshot);
                if (StateService.IsRapidCooldownStage(activeStage))
                {
                    _lblTuneBanner.Text = string.Format(
                        CultureInfo.InvariantCulture,
                        "SAFE COOLDOWN AT CO=0 ({0} — {1}). Protecting Windows recovery & motherboard boot-guard after rapid crashes.",
                        activeProf,
                        activeStage);
                    _lblTuneBanner.ForeColor = DarkTheme.AccentAmber;
                }
                else
                {
                    _lblTuneBanner.Text = string.Format(
                        CultureInfo.InvariantCulture,
                        "ACTIVE RUN IN PROGRESS ({0} — {1}). Click 'Stop Active Run' anytime to safely reset CO=0 and pause.",
                        activeProf,
                        activeStage);
                    _lblTuneBanner.ForeColor = DarkTheme.AccentCyan;
                }
            }
            else if (_snapshot.HealthState == TrayHealthState.Aborted)
            {
                string abortLine = !string.IsNullOrEmpty(_snapshot.State.AbortReason)
                    ? _snapshot.State.AbortReason
                    : ("Run halted (" + _snapshot.State.Status + "); silicon safely reset to CO=0.");
                _lblTuneBanner.Text = "RUN ABORTED (CO=0 SAFE): " + abortLine;
                _lblTuneBanner.ForeColor = DarkTheme.AccentRed;
            }
            else if (IsInterruptedResumableState())
            {
                if (string.Equals(_snapshot.State.PauseReason, "USER_LOGGED_IN", StringComparison.OrdinalIgnoreCase))
                {
                    _lblTuneBanner.Text = string.Format(
                        CultureInfo.InvariantCulture,
                        "AUTO-PAUSED AT CO=0 ON LOGON ({0}) — Session 0 yielded safely when you signed in. Click '▶ Resume {0}' below to continue.",
                        _snapshot.State.ProfileName);
                }
                else
                {
                    bool isAbortedErr = string.Equals(_snapshot.State.Status, "ABORTED_ERROR", StringComparison.OrdinalIgnoreCase);
                    _lblTuneBanner.Text = string.Format(
                        CultureInfo.InvariantCulture,
                        "{0} {1} RUN ({2}) — All completed progress preserved. Click '▶ Resume {1}' below to continue right where it left off.",
                        isAbortedErr ? "INTERRUPTED" : "PAUSED",
                        _snapshot.State.ProfileName,
                        StateService.ResolveDisplayStageLabel(_snapshot));
                }
                _lblTuneBanner.ForeColor = DarkTheme.AccentAmber;
            }
            else if (_snapshot.CanDeepenRecommended && (IsExpertMode() || _snapshot.AdvisorReport == null || !_snapshot.AdvisorReport.NeedsAnyBiosChange))
            {
                if (IsExpertMode())
                {
                    _lblTuneBanner.Text = string.Format(
                        CultureInfo.InvariantCulture,
                        "Completed {0} tune detected — select {1} with 'Deepen Existing' to skip Phases 0-3 and pick up straight at Phase 4!",
                        _snapshot.State.ProfileName,
                        _snapshot.NextRecommendedProfile);
                }
                else
                {
                    _lblTuneBanner.Text = string.Format(
                        CultureInfo.InvariantCulture,
                        "Completed {0} tune — deepen to {1} below to refine your curve.",
                        FormatWizardSpanName(_snapshot.State.ProfileName),
                        FormatWizardSpanName(_snapshot.NextRecommendedProfile));
                }
                _lblTuneBanner.ForeColor = DarkTheme.AccentGreen;
            }
            else
            {
                HardwareAdvisorReport advIdle = _snapshot.AdvisorReport;
                if (advIdle != null && advIdle.NeedsAnyBiosChange)
                {
                    bool ramUnfixed = HasRamExpoBiosFixNeeded(advIdle);
                    _lblTuneBanner.Text = ramUnfixed
                        ? "⚠ Free speed left off: Your RAM is at slow stock speed — click here or 'Fix RAM in BIOS' above before tuning!"
                        : "⚠ Recommended BIOS boost settings are still off — click here or 'Fix BIOS' above first!";
                    _lblTuneBanner.ForeColor = DarkTheme.AccentAmber;
                    _tuneBannerOpensBiosGuide = true;
                }
                else
                {
                    string liveCpu = string.IsNullOrEmpty(_snapshot.LiveCpu.CpuName) ? _snapshot.State.Hardware.CpuName : _snapshot.LiveCpu.CpuName;
                    int physCores = _snapshot.LiveCpu.PhysicalCores > 0 ? _snapshot.LiveCpu.PhysicalCores : _snapshot.State.Hardware.PhysicalCores;
                    int logThreads = _snapshot.LiveCpu.LogicalThreads > 0 ? _snapshot.LiveCpu.LogicalThreads : _snapshot.State.Hardware.LogicalThreads;
                    _lblTuneBanner.Text = IsExpertMode()
                        ? string.Format(
                            CultureInfo.InvariantCulture,
                            "Detected CPU: {0} ({1}C / {2}T). First run automatically sets up PawnIO, SmuCtl, y-cruncher, and Prime95.",
                            liveCpu,
                            physCores,
                            logThreads)
                        : string.Format(
                            CultureInfo.InvariantCulture,
                            "{0} ({1}C) ready — pick a speed below.",
                            FormatShortCpuName(liveCpu),
                            physCores);
                    _lblTuneBanner.ForeColor = DarkTheme.TextPrimary;
                }
            }
            if (_tuneBannerPanel != null) _tuneBannerPanel.Cursor = _tuneBannerOpensBiosGuide ? Cursors.Hand : Cursors.Default;
            if (_lblTuneBanner != null) _lblTuneBanner.Cursor = _tuneBannerOpensBiosGuide ? Cursors.Hand : Cursors.Default;
            _tuneBannerPanel.Invalidate();

            // Update 4 speed cards (Simple Idle respects Deepen locked tiers vs Start Fresh unlocked tiers!)
            bool expertTab1 = IsExpertMode();
            if (cpuMismatch)
            {
                _deepenMode = false;
            }
            bool hasExistingCompleted = !cpuMismatch && HasExistingMatchingCompletedTune();
            int curDoneRank = 0;
            string nextDeepenProf = "Standard";
            bool canDeepenExisting = !cpuMismatch && CanWizardDeepenExistingTune(out curDoneRank, out nextDeepenProf);
            bool isInterrupted = !cpuMismatch && IsInterruptedResumableState();
            bool isMaxDepthDone = hasExistingCompleted && curDoneRank >= 4;

            if (!expertTab1 && hasExistingCompleted && !isInterrupted && _deepenMode)
            {
                if (canDeepenExisting && StateService.GetProfileRank(_selectedTuneProfile) <= curDoneRank)
                {
                    _selectedTuneProfile = nextDeepenProf;
                }
                else if (isMaxDepthDone)
                {
                    _selectedTuneProfile = "FullWeek";
                }
            }

            UpdateSpeedCardDurationEstimates(!expertTab1);
            for (int i = 0; i < _speedCards.Length; i++)
            {
                SpeedProfileCard card = _speedCards[i];
                int cardRank = StateService.GetProfileRank(card.ProfileKey);
                if (expertTab1)
                {
                    card.IsCompletedLocked = false;
                    card.IsCurrentActiveTier = false;
                    card.Selected = string.Equals(card.ProfileKey, _selectedTuneProfile, StringComparison.OrdinalIgnoreCase);
                    card.BadgeText = string.Empty;
                    if (isInterrupted && string.Equals(card.ProfileKey, _snapshot.State.ProfileName, StringComparison.OrdinalIgnoreCase))
                    {
                        card.BadgeText = "RESUME READY";
                        card.BadgeColor = DarkTheme.AccentAmber;
                    }
                    else if (!cpuMismatch && _snapshot.CanDeepenRecommended && string.Equals(card.ProfileKey, _snapshot.NextRecommendedProfile, StringComparison.OrdinalIgnoreCase))
                    {
                        card.BadgeText = "NEXT: DEEPEN PHASE 4";
                        card.BadgeColor = DarkTheme.AccentGreen;
                    }
                    else if (string.Equals(card.ProfileKey, "Standard", StringComparison.OrdinalIgnoreCase))
                    {
                        card.BadgeText = "RECOMMENDED";
                        card.BadgeColor = DarkTheme.AccentCyan;
                    }
                }
                else if (isInterrupted)
                {
                    card.IsCompletedLocked = false;
                    card.IsCurrentActiveTier = false;
                    card.Selected = string.Equals(card.ProfileKey, _selectedTuneProfile, StringComparison.OrdinalIgnoreCase);
                    if (string.Equals(card.ProfileKey, _snapshot.State.ProfileName, StringComparison.OrdinalIgnoreCase))
                    {
                        card.BadgeText = "Resume Ready";
                        card.BadgeColor = DarkTheme.AccentAmber;
                    }
                    else if (string.Equals(card.ProfileKey, "Standard", StringComparison.OrdinalIgnoreCase))
                    {
                        card.BadgeText = "★ Popular";
                        card.BadgeColor = DarkTheme.AccentCyan;
                    }
                    else
                    {
                        card.BadgeText = string.Empty;
                        card.BadgeColor = DarkTheme.AccentCyan;
                    }
                }
                else if (hasExistingCompleted && _deepenMode && (canDeepenExisting || isMaxDepthDone))
                {
                    bool locked = cardRank <= curDoneRank;
                    card.IsCompletedLocked = locked;
                    card.IsCurrentActiveTier = (cardRank == curDoneRank);
                    if (locked)
                    {
                        card.Selected = false;
                        card.BadgeText = (cardRank == curDoneRank) ? "✓ Current" : "✓ Done";
                        card.BadgeColor = (cardRank == curDoneRank) ? DarkTheme.AccentGreen : DarkTheme.TextMuted;
                    }
                    else
                    {
                        card.BadgeText = (cardRank == curDoneRank + 1) ? "★ Next Step" : string.Empty;
                        card.BadgeColor = DarkTheme.AccentGreen;
                        card.Selected = string.Equals(card.ProfileKey, _selectedTuneProfile, StringComparison.OrdinalIgnoreCase);
                    }
                }
                else
                {
                    card.IsCompletedLocked = false;
                    card.IsCurrentActiveTier = false;
                    card.Selected = string.Equals(card.ProfileKey, _selectedTuneProfile, StringComparison.OrdinalIgnoreCase);
                    if (hasExistingCompleted && cardRank == curDoneRank)
                    {
                        card.BadgeText = "Current Tier";
                        card.BadgeColor = DarkTheme.AccentGreen;
                    }
                    else if (string.Equals(card.ProfileKey, "Standard", StringComparison.OrdinalIgnoreCase))
                    {
                        card.BadgeText = "★ Popular";
                        card.BadgeColor = DarkTheme.AccentCyan;
                    }
                    else
                    {
                        card.BadgeText = string.Empty;
                        card.BadgeColor = DarkTheme.AccentCyan;
                    }
                }
                card.Invalidate();
            }

            if (!_snapshot.IsRunActive)
            {
                _simpleStopRequested = false;
            }
            if (!expertTab1)
            {
                ApplyTab1ExperienceLayout(false);
            }
            SyncTuneModeButtons();
            UpdateSiliconVfCardUi();

            _btnRunAbBench.Enabled = !_snapshot.IsRunActive &&
                (_snapshot.State.IsSampleShowcase ||
                 (_snapshot.State.HasState && string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase)));
            _btnLaunchTune.Enabled = !_snapshot.IsRunActive;
            if (_btnSimpleLaunchTune != null) _btnSimpleLaunchTune.Enabled = !_snapshot.IsRunActive;
            _btnStopRun.Enabled = _snapshot.IsRunActive;
            if (_btnSimpleStopRun != null) _btnSimpleStopRun.Enabled = _snapshot.IsRunActive;
            if (_simpleTuneHeaderPanel != null) _simpleTuneHeaderPanel.Invalidate();
            if (_simpleTuneCtaCard != null) _simpleTuneCtaCard.Invalidate();
            _liveProgressCard.Invalidate();

            string lanIp = (_snapshot.State != null && _snapshot.State.IsSampleShowcase)
                ? "192.168.1.66"
                : StateService.ResolveLocalLanIPv4();
            string lanUrl = StateService.BuildLanDashboardUrl(lanIp, 8484);
            if (_currentLanQrUrl == null || !string.Equals(_currentLanQrUrl, lanUrl, StringComparison.Ordinal))
            {
                _currentLanQrUrl = lanUrl;
                _lanQrDisplay.SetPayload(lanUrl);
            }
            if (!string.IsNullOrEmpty(lanUrl))
            {
                _lblLanQrUrl.Text = lanUrl;
                _lblLanQrUrl.ForeColor = _snapshot.IsRunActive ? DarkTheme.AccentGreen : DarkTheme.AccentCyan;
                _btnCopyLanQrUrl.Enabled = true;
            }
            else
            {
                _lblLanQrUrl.Text = "No Wi-Fi / LAN IPv4";
                _lblLanQrUrl.ForeColor = DarkTheme.TextMuted;
                _btnCopyLanQrUrl.Enabled = false;
            }
            _lanQrCard.Invalidate();

            // Recent events list
            _eventsListBox.BeginUpdate();
            _eventsListBox.Items.Clear();
            if (_snapshot.RecentEvents.Count == 0)
            {
                _eventsListBox.Items.Add("[INFO] No run events logged yet. Launch a tuning profile above to begin.");
            }
            else
            {
                for (int i = 0; i < _snapshot.RecentEvents.Count; i++)
                {
                    LogEventEntry ev = _snapshot.RecentEvents[i];
                    string ts = StateService.FormatShortUtc(ev.TimestampUtc);
                    string phaseTag = string.IsNullOrEmpty(ev.Phase) ? string.Empty : ("[" + ev.Phase + "] ");
                    _eventsListBox.Items.Add(string.Format(CultureInfo.InvariantCulture, "{0} [{1}] {2}{3}", ts, ev.Level, phaseTag, ev.Message));
                }
            }
            _eventsListBox.EndUpdate();
        }

        private bool IsInterruptedResumableState()
        {
            if (_snapshot == null || _snapshot.State == null || !_snapshot.State.HasState) return false;
            if (_snapshot.CpuMatch == null || !_snapshot.CpuMatch.Matches) return false;
            if (string.IsNullOrEmpty(_snapshot.State.ProfileName)) return false;
            return string.Equals(_snapshot.State.Status, "PAUSED", StringComparison.OrdinalIgnoreCase) ||
                   string.Equals(_snapshot.State.Status, "ABORTED_ERROR", StringComparison.OrdinalIgnoreCase);
        }

        private bool CanResumeSelectedProfile()
        {
            return IsInterruptedResumableState() &&
                   string.Equals(_selectedTuneProfile, _snapshot.State.ProfileName, StringComparison.OrdinalIgnoreCase);
        }

        private void SelectTuneProfile(string profileKey)
        {
            _selectedTuneProfile = profileKey;
            if (IsExpertMode())
            {
                bool canResumeThis = CanResumeSelectedProfile();
                bool canDeepenThis = !canResumeThis && CanDeepenSelectedProfile();
                _resumeInterruptedMode = canResumeThis;
                _deepenMode = canDeepenThis;
            }
            else
            {
                // In Simple Mode, Deepen / Resume vs Start Fresh is controlled by the top
                // segmented toggle; picking a speed card must never hijack Start Fresh back
                // into Deepen or Resume.
                if (_resumeInterruptedMode && !CanResumeSelectedProfile())
                {
                    _resumeInterruptedMode = false;
                }
                if (_deepenMode && !CanDeepenSelectedProfile() && !IsSimpleTuneMaxDepthSelected())
                {
                    _deepenMode = false;
                }
            }
            BindTab1();
        }

        private bool CanDeepenSelectedProfile()
        {
            if (_snapshot == null || !_snapshot.State.HasState || !_snapshot.CpuMatch.Matches) return false;
            if (!string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase)) return false;
            if (!_snapshot.State.HasBaselineAndPbo && !_snapshot.State.IsSampleShowcase) return false;
            int srcRank = StateService.GetProfileRank(_snapshot.State.ProfileName);
            int dstRank = StateService.GetProfileRank(_selectedTuneProfile);
            return srcRank >= 1 && dstRank > srcRank;
        }

        private void SyncTuneModeButtons()
        {
            bool expert = IsExpertMode();
            bool canResume = CanResumeSelectedProfile();
            bool canDeepen = !canResume && CanDeepenSelectedProfile();
            string freshBase = expert ? "Start Fresh (CO = 0)" : "Start Fresh";
            if (canResume)
            {
                string resumeBase = expert ? "Resume Interrupted Run" : "Resume Paused Run";
                _btnModeDeepen.Text = (_resumeInterruptedMode ? "● " : "○ ") + resumeBase;
                _btnModeDeepen.Enabled = true;
                _btnModeDeepen.Selected = _resumeInterruptedMode;
                _deepenMode = false;
                _btnModeFresh.Text = (!_resumeInterruptedMode ? "● " : "○ ") + freshBase;
            }
            else
            {
                string deepenBase = expert
                    ? (canDeepen ? "Deepen (Skip Ph 0-3)" : "Deepen Existing (Skip Ph 0-3)")
                    : "Build on Last Tune";
                bool keepSimpleMaxDepth = !expert && IsSimpleTuneMaxDepthSelected();
                _btnModeDeepen.Text = canDeepen ? ((_deepenMode ? "● " : "○ ") + deepenBase) : deepenBase;
                _btnModeDeepen.Enabled = canDeepen;
                if (!canDeepen && !keepSimpleMaxDepth)
                {
                    _deepenMode = false;
                }
                _btnModeDeepen.Selected = _deepenMode && canDeepen;
                _resumeInterruptedMode = false;
                _btnModeFresh.Text = (!_deepenMode ? "● " : "○ ") + freshBase;
            }
            bool showRadioToggle = expert || canResume || canDeepen;
            if (!showRadioToggle)
            {
                _btnModeFresh.Text = freshBase;
                _btnModeFresh.Selected = false;
            }
            else
            {
                _btnModeFresh.Selected = (!_deepenMode && !_resumeInterruptedMode);
            }

            if (_btnLaunchTune != null)
            {
                string prof = string.IsNullOrEmpty(_selectedTuneProfile) ? "Standard" : _selectedTuneProfile;
                string displayProf = IsExpertMode() ? prof : FormatWizardSpanName(prof);
                bool hasExistingCompleted = HasExistingMatchingCompletedTune();
                bool isMaxDepth = IsSimpleTuneMaxDepthSelected();
                string ctaText;
                Color ctaAccent;
                if (_snapshot != null && _snapshot.IsRunActive)
                {
                    ctaText = "Tuning Active...";
                    ctaAccent = DarkTheme.AccentCyan;
                }
                else if (canResume && _resumeInterruptedMode)
                {
                    ctaText = "▶ Resume " + displayProf;
                    ctaAccent = DarkTheme.AccentGreen;
                }
                else if (!expert && isMaxDepth)
                {
                    ctaText = "✓ Keep Full Week Tune";
                    ctaAccent = DarkTheme.AccentGreen;
                }
                else if (canDeepen && _deepenMode)
                {
                    ctaText = expert ? ("▶ Deepen " + displayProf) : ("▶ Deepen to " + displayProf);
                    ctaAccent = DarkTheme.AccentCyan;
                }
                else if (!expert && hasExistingCompleted && !IsInterruptedResumableState())
                {
                    ctaText = "▶ Start Fresh — " + displayProf;
                    ctaAccent = DarkTheme.AccentCyan;
                }
                else
                {
                    ctaText = "▶ Start " + displayProf;
                    ctaAccent = DarkTheme.AccentCyan;
                }

                _btnLaunchTune.Text = ctaText;
                _btnLaunchTune.AccentColor = ctaAccent;
                if (_btnSimpleLaunchTune != null)
                {
                    _btnSimpleLaunchTune.Text = ctaText;
                    _btnSimpleLaunchTune.AccentColor = ctaAccent;
                }
            }

            if (_btnSimpleModeDeepen != null && _btnSimpleModeFresh != null)
            {
                bool hasExisting = HasExistingMatchingCompletedTune();
                bool isInterrupted = IsInterruptedResumableState();
                int curRank;
                string nextProf;
                bool canDeepenAny = CanWizardDeepenExistingTune(out curRank, out nextProf);
                bool isMaxDepth = hasExisting && curRank >= 4;
                bool showModeToggle = hasExisting || isInterrupted;

                _btnSimpleModeDeepen.Visible = showModeToggle;
                _btnSimpleModeFresh.Visible = showModeToggle;
                if (isInterrupted)
                {
                    _btnSimpleModeDeepen.Text = "Resume Paused Run";
                    _btnSimpleModeDeepen.Enabled = true;
                    _btnSimpleModeDeepen.Selected = _resumeInterruptedMode;
                    _btnSimpleModeFresh.Text = "Start Fresh";
                    _btnSimpleModeFresh.Selected = !_resumeInterruptedMode;
                }
                else if (hasExisting)
                {
                    _btnSimpleModeDeepen.Text = isMaxDepth ? "✓ Full Week Complete" : "Deepen Current Tune";
                    _btnSimpleModeDeepen.Enabled = canDeepenAny || isMaxDepth;
                    _btnSimpleModeDeepen.Selected = _deepenMode && (canDeepenAny || isMaxDepth);
                    _btnSimpleModeFresh.Text = "Start Fresh";
                    _btnSimpleModeFresh.Selected = !_btnSimpleModeDeepen.Selected;
                }
            }
            UpdateSpeedCardDurationEstimates(!expert);
            if (_speedCards != null)
            {
                for (int si = 0; si < _speedCards.Length; si++)
                {
                    if (_speedCards[si] != null) _speedCards[si].Invalidate();
                }
            }
        }

        private void OnTuneBannerClicked(object sender, EventArgs e)
        {
            if (_tuneBannerOpensBiosGuide)
            {
                SetWizardStep(2);
            }
        }

        private void OnLaunchTuneClicked(object sender, EventArgs e)
        {
            if (_snapshot != null && _snapshot.IsRunActive) return;
            bool isResume = _resumeInterruptedMode && CanResumeSelectedProfile();
            bool isDeepen = !isResume && _deepenMode && CanDeepenSelectedProfile();
            bool forceFresh = !isResume && !isDeepen;

            HardwareAdvisorReport advLaunch = (_snapshot != null) ? _snapshot.AdvisorReport : null;
            bool ramNeedsFix = HasRamExpoBiosFixNeeded(advLaunch);
            if (_snapshot != null && !_snapshot.State.IsSampleShowcase && !_resumeInterruptedMode && !_deepenMode && ramNeedsFix)
            {
                using (BiosSkipWarningDialog dlg = new BiosSkipWarningDialog(advLaunch, true))
                {
                    dlg.ShowDialog(this);
                    if (!dlg.SkipConfirmed)
                    {
                        SetWizardStep(2);
                        return;
                    }
                }
            }

            if (forceFresh && IsInterruptedResumableState() && (_snapshot == null || !_snapshot.State.IsSampleShowcase))
            {
                DialogResult confirmFresh = MessageBox.Show(
                    this,
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "Start Fresh (CO = 0) will archive your paused {0} run ({1:F0}% complete — {2}) and restart from Phase 0.\n\nStart Fresh anyway? (Click 'No' to keep your paused progress.)",
                        _snapshot.State.ProfileName,
                        _snapshot.State.Progress.PercentComplete,
                        StateService.ResolveDisplayStageLabel(_snapshot)),
                    "Undervolty — Start Fresh or Resume?",
                    MessageBoxButtons.YesNo,
                    MessageBoxIcon.Warning);
                if (confirmFresh != DialogResult.Yes)
                {
                    if (CanResumeSelectedProfile())
                    {
                        _resumeInterruptedMode = true;
                        SyncTuneModeButtons();
                    }
                    ShowTab1TransientBanner(
                        string.Format(CultureInfo.InvariantCulture, "Kept paused progress — click '▶ Resume {0}' when ready.", _snapshot.State.ProfileName),
                        DarkTheme.AccentGreen,
                        4500);
                    return;
                }
            }

            ShowTab1TransientBanner(
                string.Format(CultureInfo.InvariantCulture, "Approve Windows UAC prompt to {0} {1}...", isResume ? "resume" : "start", _selectedTuneProfile),
                DarkTheme.AccentCyan,
                8000);
            _btnLaunchTune.ShowTransientFeedback("Approve UAC...", DarkTheme.AccentCyan, 4000);
            if (_btnSimpleLaunchTune != null) _btnSimpleLaunchTune.ShowTransientFeedback("Approve UAC...", DarkTheme.AccentCyan, 4000);
            Update();

            string err;
            bool ok = StateService.LaunchElevatedTuningRun(_repoRoot, _selectedTuneProfile, isDeepen, forceFresh, isResume, false, _useSmartVfSeed, out err);
            if (ok)
            {
                StateService.EnsureWebDashboardRunningAsync(_repoRoot, 8484);
                string launchedLabel = isResume ? "✓ Resumed!" : "✓ Launched!";
                _btnLaunchTune.ShowTransientFeedback(launchedLabel, DarkTheme.AccentGreen, 2600);
                if (_btnSimpleLaunchTune != null) _btnSimpleLaunchTune.ShowTransientFeedback(launchedLabel, DarkTheme.AccentGreen, 2600);
                ShowTab1TransientBanner(
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "{0} {1} — Elevated PowerShell 7 window opened; connecting live telemetry...",
                        isResume ? "RESUMED" : "LAUNCHED",
                        _selectedTuneProfile),
                    DarkTheme.AccentGreen,
                    7000);
            }
            else
            {
                bool wasCancelled = StateService.IsUserCancelledError(err);
                string fbLabel = wasCancelled ? "Cancelled" : "Launch Error";
                Color fbColor = wasCancelled ? DarkTheme.AccentAmber : DarkTheme.AccentRed;
                _btnLaunchTune.ShowTransientFeedback(fbLabel, fbColor, 2200);
                if (_btnSimpleLaunchTune != null) _btnSimpleLaunchTune.ShowTransientFeedback(fbLabel, fbColor, 2200);
                ShowTab1TransientBanner(
                    "Run did not start: " + (string.IsNullOrEmpty(err) ? "Cancelled." : err),
                    fbColor,
                    7000);
            }
        }

        private void OnRunAbBenchClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || _snapshot.IsRunActive) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                ShowTab1TransientBanner(
                    "Sample preview active — complete a real tuning run first to run Stock (CO=0) vs Tuned A/B Benchmarks.",
                    DarkTheme.AccentAmber,
                    5000);
                return;
            }
            if (!_snapshot.State.HasState || !string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                return;
            }

            ShowTab1TransientBanner(
                "Approve UAC to run Desktop Stock (CO=0) vs Tuned A/B Benchmarks (auto-includes Cinebench 2024 if installed)...",
                DarkTheme.AccentPurple,
                8000);
            _btnRunAbBench.ShowTransientFeedback("Approve UAC...", DarkTheme.AccentPurple, 4000);
            Update();

            string err;
            bool ok = StateService.LaunchElevatedAbBenchmark(_repoRoot, out err);
            if (ok)
            {
                _btnRunAbBench.ShowTransientFeedback("✓ Launched!", DarkTheme.AccentGreen, 2600);
                ShowTab1TransientBanner(
                    "LAUNCHED A/B Benchmark — Elevated PowerShell 7 window opened for Stock (CO=0) vs Tuned desktop comparison.",
                    DarkTheme.AccentGreen,
                    7000);
            }
            else
            {
                bool wasCancelled = StateService.IsUserCancelledError(err);
                string fbLabel = wasCancelled ? "Cancelled" : "Launch Error";
                Color fbColor = wasCancelled ? DarkTheme.AccentAmber : DarkTheme.AccentRed;
                _btnRunAbBench.ShowTransientFeedback(fbLabel, fbColor, 2200);
                ShowTab1TransientBanner(
                    "A/B Benchmark did not start: " + (string.IsNullOrEmpty(err) ? "Cancelled." : err),
                    fbColor,
                    7000);
            }
        }

        private void OnVerifyRamImcClicked(object sender, EventArgs e)
        {
            if (_snapshot != null && _snapshot.IsRunActive)
            {
                MessageBox.Show(
                    this,
                    "A tuning run is currently active. Please pause or wait for it to finish before running the 5-minute RAM & IMC stability check.",
                    "Undervolty — Tuning Run Active",
                    MessageBoxButtons.OK,
                    MessageBoxIcon.Information);
                SetStatusMessage("Wait for or stop the active tuning run before testing RAM & IMC.", DarkTheme.AccentAmber);
                return;
            }

            if (_btnVerifyRamImc != null)
            {
                _btnVerifyRamImc.ShowTransientFeedback("Approve UAC...", DarkTheme.AccentGreen, 4000);
            }
            SetStatusMessage("Approve Windows UAC to launch 5-minute RAM & IMC stability check (CO=0)...", DarkTheme.AccentCyan);
            Update();

            string err;
            bool ok = StateService.LaunchElevatedRamImcVerify(_repoRoot, 5, out err);
            if (ok)
            {
                if (_btnVerifyRamImc != null)
                {
                    _btnVerifyRamImc.ShowTransientFeedback("✓ Launched!", DarkTheme.AccentGreen, 2600);
                }
                SetStatusMessage("Launched 5-minute RAM & IMC stability check in elevated PowerShell 7 console.", DarkTheme.AccentGreen);
            }
            else
            {
                bool wasCancelled = StateService.IsUserCancelledError(err);
                string fbLabel = wasCancelled ? "Cancelled" : "Launch Error";
                Color fbColor = wasCancelled ? DarkTheme.AccentAmber : DarkTheme.AccentRed;
                if (_btnVerifyRamImc != null)
                {
                    _btnVerifyRamImc.ShowTransientFeedback(fbLabel, fbColor, 2200);
                }
                SetStatusMessage(
                    "RAM & IMC test did not start: " + (string.IsNullOrEmpty(err) ? "Cancelled." : err),
                    fbColor);
            }
        }

        private void OnStopRunClicked(object sender, EventArgs e)
        {
            try
            {
                StateService.RequestGracefulStop(_snapshot.StateDir);
                _simpleStopRequested = true;
                _btnStopRun.ShowTransientFeedback("✓ Stopping...", DarkTheme.AccentAmber, 2500);
                if (_btnSimpleStopRun != null) _btnSimpleStopRun.ShowTransientFeedback("✓ Stopping...", DarkTheme.AccentAmber, 2500);
                if (_liveProgressCard != null) _liveProgressCard.Invalidate();
                ShowTab1TransientBanner(
                    "Stop signal written (state\\stop.requested) — active run will reset CO=0 and pause cleanly.",
                    DarkTheme.AccentAmber,
                    6000);
            }
            catch (Exception ex)
            {
                ShowTab1TransientBanner("Failed to request stop: " + ex.Message, DarkTheme.AccentRed, 6000);
            }
        }

        private void UpdateFreshInstallBannerVisibility()
        {
            if (_freshRestoreBanner == null || _dialCard == null || _snapshot == null) return;
            bool isCpuUpgrade = IsCpuUpgradeWizardMode();
            bool showFresh = !_snapshot.State.HasState && !_snapshot.State.IsSampleShowcase;
            bool showUpgradeBanner = isCpuUpgrade;
            bool showAborted = !showFresh && !showUpgradeBanner && !_snapshot.State.IsSampleShowcase &&
                _snapshot.State.HasState &&
                _snapshot.State.Status.StartsWith("ABORTED", StringComparison.OrdinalIgnoreCase);

            _freshBannerOpensUpgradeWizard = showUpgradeBanner;
            _freshRestoreBanner.Visible = showFresh || showUpgradeBanner;
            if (showUpgradeBanner)
            {
                string liveCpuShort = (_snapshot.LiveCpu != null && !string.IsNullOrEmpty(_snapshot.LiveCpu.CpuName))
                    ? FormatShortCpuName(_snapshot.LiveCpu.CpuName)
                    : "New CPU";
                string prevCpuShort = GetPreviousCpuShortName();
                _lblFreshTitle.Text = string.Format(
                    CultureInfo.InvariantCulture,
                    "New CPU Detected: {0} — Setup & Fresh Tune Needed",
                    liveCpuShort);
                _lblFreshTitle.ForeColor = DarkTheme.AccentAmber;
                _lblFreshSub.Text = !string.IsNullOrEmpty(prevCpuShort)
                    ? string.Format(CultureInfo.InvariantCulture, "CPU safely at stock CO = 0. Your {0} tunes are preserved in Profiles.", prevCpuShort)
                    : "CPU safely at stock CO = 0. Run New CPU Setup to check BIOS & tune.";
                _lblFreshSub.ForeColor = DarkTheme.TextPrimary;
                _btnFreshCheckCloud.Text = "▶ Run New CPU Setup";
                _btnFreshCheckCloud.AccentColor = DarkTheme.AccentAmber;
                _btnFreshImport.Text = "Check Cloud Backup";
                _btnFreshImport.AccentColor = DarkTheme.AccentCyan;
                _freshRestoreBanner.Invalidate();
            }
            else if (showFresh)
            {
                _lblFreshTitle.Text = "Fresh Install Detected — Restore Your Previous AM5 Tune?";
                _lblFreshTitle.ForeColor = DarkTheme.TextPrimary;
                if (_detectedPortableFolders == null || _detectedPortableFolders.Count == 0)
                {
                    _lblFreshSub.Text = "Check your anonymous Cloud Backup (Motherboard + CPU) or import a portable Undervolty folder.";
                    _lblFreshSub.ForeColor = DarkTheme.TextSecondary;
                }
                _btnFreshCheckCloud.Text = "Check Cloud Backup";
                _btnFreshCheckCloud.AccentColor = DarkTheme.AccentCyan;
                _btnFreshImport.Text = "Import Portable Tune...";
                _btnFreshImport.AccentColor = DarkTheme.AccentGreen;
                _freshRestoreBanner.Invalidate();
            }

            _abortedBannerActive = showAborted;
            if (_abortedBanner != null)
            {
                _abortedBanner.Visible = showAborted;
                if (showAborted)
                {
                    bool isEclkAbort = string.Equals(_snapshot.State.AbortCategory, "ECLK_FREQUENCY_CEILING", StringComparison.OrdinalIgnoreCase) ||
                        (_snapshot.State.Hardware.BclkMhz > 100.5 && _snapshot.State.HasBaselineAndPbo);
                    if (isEclkAbort)
                    {
                        _lblAbortedTitle.Text = string.Format(
                            CultureInfo.InvariantCulture,
                            "Run Aborted — eCLK {0:F2} MHz Ceiling Hit (Silicon Safe at CO = 0)",
                            _snapshot.State.Hardware.BclkMhz);
                    }
                    else if (string.Equals(_snapshot.State.Status, "ABORTED_THERMAL_LIMIT", StringComparison.OrdinalIgnoreCase))
                    {
                        _lblAbortedTitle.Text = "Run Aborted — Thermal Cap Reached (Silicon Safe at CO = 0)";
                    }
                    else
                    {
                        _lblAbortedTitle.Text = "Run Aborted — Silicon Safely Held at Stock CO = 0";
                    }
                    _lblAbortedSub.Text = !string.IsNullOrEmpty(_snapshot.State.AbortReason)
                        ? _snapshot.State.AbortReason
                        : "No verified Curve Optimizer offsets were produced. Load a saved profile or adjust BIOS and re-tune.";
                    _abortedBanner.Invalidate();
                }
            }
            _dialCard.Visible = (!showFresh && !showUpgradeBanner && !showAborted);
            if (_tab0Panel != null)
            {
                _tab0Panel.Invalidate(true);
            }

            if (showFresh && !showUpgradeBanner && !_portableScanStarted)
            {
                _portableScanStarted = true;
                string dataRoot = _snapshot.DataRoot;
                string repoRoot = _snapshot.RepoRoot;
                ThreadPool.QueueUserWorkItem(delegate
                {
                    List<PortableFolderCandidate> found = StateService.DetectImportablePortableFolders(dataRoot, repoRoot);
                    try
                    {
                        if (!IsDisposed && IsHandleCreated)
                        {
                            BeginInvoke((Action)delegate
                            {
                                _detectedPortableFolders = found ?? new List<PortableFolderCandidate>();
                                if (_detectedPortableFolders.Count > 0)
                                {
                                    PortableFolderCandidate top = _detectedPortableFolders[0];
                                    string shortFolder = Path.GetFileName(top.FolderPath.TrimEnd('\\', '/')) ?? top.FolderPath;
                                    string shortCpu = (top.CpuName ?? "AM5").Replace("AMD ", string.Empty).Replace(" Processor", string.Empty);
                                    _lblFreshSub.Text = string.Format(
                                        CultureInfo.InvariantCulture,
                                        "Found portable tune in '{0}' ({1}, {2}, Avg {3:F1} CO) — click Import to restore!",
                                        shortFolder,
                                        shortCpu,
                                        top.ProfileName,
                                        top.AvgCo);
                                    _lblFreshSub.ForeColor = DarkTheme.AccentGreen;
                                }
                            });
                        }
                    }
                    catch
                    {
                    }
                });
            }
        }

        private void BindTab2ProfilesAndCloud()
        {
            if (_snapshot == null) return;

            bool isCompletedTab2 = _snapshot.State.HasState &&
                string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
            double? activeAvg = null;
            if ((isCompletedTab2 || _snapshot.State.IsSampleShowcase) && _snapshot.State.Cores.Count > 0)
            {
                double s = 0.0;
                for (int i = 0; i < _snapshot.State.Cores.Count; i++) s += _snapshot.State.Cores[i].FinalRecommendedCo;
                activeAvg = s / _snapshot.State.Cores.Count;
            }

            _profileVaultControl.SetProfiles(_snapshot.SavedProfiles, _snapshot.State.AllCoreOpsPerSec, activeAvg);
            _btnVaultSaveCurrent.Enabled = (isCompletedTab2 || _snapshot.State.IsSampleShowcase) && _snapshot.State.Cores.Count > 0;
            bool hasSelectedProf = (_profileVaultControl.SelectedProfile != null);
            _btnVaultExport.Enabled = hasSelectedProf;
            if (_btnVaultView != null) _btnVaultView.Enabled = hasSelectedProf;

            if (_snapshot.IsCloudShowcaseSynced && !_hasQueriedCloud && _snapshot.CloudProfiles != null && _snapshot.CloudProfiles.Count > 0)
            {
                _fetchedCloudProfiles = new List<CloudVaultProfile>(_snapshot.CloudProfiles);
                _hasQueriedCloud = true;
            }

            bool optedIn = _snapshot.TelemetryConsent != null && _snapshot.TelemetryConsent.OptedIn;
            _btnCloudConsentToggle.Selected = optedIn;
            if (IsExpertMode())
            {
                _btnCloudConsentToggle.Text = optedIn
                    ? "Cloud Backup Consent: Enabled"
                    : "Cloud Backup Consent: Off (Click to Opt In)";
            }
            else
            {
                _btnCloudConsentToggle.Text = "Auto Backup";
            }
            _btnCloudConsentToggle.AccentColor = optedIn ? DarkTheme.AccentGreen : DarkTheme.TextSecondary;

            _btnCloudCheck.Enabled = !_cloudBusy;
            _btnCloudSyncAll.Enabled = !_cloudBusy && _snapshot.SavedProfiles.Count > 0;
            _btnCloudDelete.Enabled = !_cloudBusy;

            _lblVaultStatus.Text = _vaultStatusMessage;
            _lblVaultStatus.ForeColor = _vaultStatusColor;

            string emptyCloudMsg = _hasQueriedCloud
                ? "No cloud backups found for this Motherboard + CPU hash yet. Save a profile and click 'Sync Profiles to Cloud'."
                : "Click 'Check / Restore Cloud Backups' to query anonymous backups for this Motherboard + CPU on Cloudflare.";
            _cloudBackupsList.SetCloudProfiles(_fetchedCloudProfiles, emptyCloudMsg);
            if (_vaultActionCard != null) _vaultActionCard.Invalidate();
            _cloudVaultCard.Invalidate();
        }

        private void SetVaultStatus(string msg, Color color)
        {
            _vaultStatusMessage = msg;
            _vaultStatusColor = color;
            if (_lblVaultStatus != null)
            {
                _lblVaultStatus.Text = msg;
                _lblVaultStatus.ForeColor = color;
            }
            if (_vaultActionCard != null) _vaultActionCard.Invalidate();
            if (_cloudVaultCard != null) _cloudVaultCard.Invalidate();
            SetStatusMessage(msg, color);
        }

        private void OnSaveCurrentProfileClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || !_snapshot.State.HasState || _snapshot.State.Cores.Count == 0) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview active — run or import a real tune first.", DarkTheme.AccentAmber);
                return;
            }
            if (!string.Equals(_snapshot.State.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase))
            {
                SetVaultStatus("Cannot save profile: current run is not COMPLETED (no verified CO offsets).", DarkTheme.AccentRed);
                return;
            }

            double sum = 0.0;
            for (int i = 0; i < _snapshot.State.Cores.Count; i++) sum += _snapshot.State.Cores[i].FinalRecommendedCo;
            double avg = sum / _snapshot.State.Cores.Count;
            string profLabel = string.IsNullOrEmpty(_snapshot.State.ProfileName) ? "Custom" : _snapshot.State.ProfileName;
            double detectedBclk = 100.0;
            if (_snapshot.State.Hardware != null && _snapshot.State.Hardware.BclkMhz >= 95.0 && Math.Abs(_snapshot.State.Hardware.BclkMhz - 100.0) >= 0.25)
            {
                detectedBclk = _snapshot.State.Hardware.BclkMhz;
            }
            else if (_snapshot.ActiveSavedProfileBclk.HasValue && _snapshot.ActiveSavedProfileBclk.Value >= 95.0)
            {
                detectedBclk = _snapshot.ActiveSavedProfileBclk.Value;
            }
            else if (_snapshot.LiveCpu != null && _snapshot.LiveCpu.BclkMhz >= 95.0)
            {
                detectedBclk = _snapshot.LiveCpu.BclkMhz;
            }
            string suggestedName = string.Format(CultureInfo.InvariantCulture, "BCLK {0:F1} — {1} ({2:F1})", detectedBclk, profLabel, avg);
            double suggestedBclk = detectedBclk;
            bool optedIn = _snapshot.TelemetryConsent != null && _snapshot.TelemetryConsent.OptedIn;

            using (SaveProfileDialog dlg = new SaveProfileDialog(suggestedName, suggestedBclk, string.Empty, optedIn))
            {
                if (dlg.ShowDialog(this) != DialogResult.OK) return;

                string err;
                SavedProfileEntry saved = StateService.SaveCurrentAsNamedProfile(
                    _snapshot.StateDir,
                    _snapshot.ProfilesDir,
                    dlg.ProfileName,
                    dlg.Notes,
                    dlg.BclkMhz,
                    null,
                    out err);

                if (saved == null)
                {
                    SetVaultStatus(string.IsNullOrEmpty(err) ? "Could not save profile." : err, DarkTheme.AccentRed);
                    return;
                }

                if (dlg.SyncToCloud)
                {
                    if (!optedIn)
                    {
                        StateService.SaveTelemetryConsent(_snapshot.StateDir, true, "TrayApp_SaveProfile");
                    }
                    RefreshData(false);
                    SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Saved '{0}' locally — syncing to Cloud Vault...", saved.Name), DarkTheme.AccentCyan);
                    SyncSingleProfileToCloudAsync(saved);
                    TriggerSiliconLotterySyncAsync(saved.RawState, saved.BclkMhz, _snapshot.StateDir, saved.FilePath, !optedIn);
                }
                else
                {
                    RefreshData(false);
                    if (optedIn)
                    {
                        TriggerSiliconLotterySyncAsync(saved.RawState, saved.BclkMhz, _snapshot.StateDir, saved.FilePath, false);
                    }
                    SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Saved '{0}' to local Profile Vault.", saved.Name), DarkTheme.AccentGreen);
                }
            }
        }

        private void OnCreateOrUpdateUsbClicked(object sender, EventArgs e)
        {
            if (_snapshot == null) return;
            string scriptPath = Path.Combine(_snapshot.RepoRoot, "scripts", "New-UndervoltyUsb.ps1");
            if (!File.Exists(scriptPath))
            {
                SetVaultStatus("New-UndervoltyUsb.ps1 not found in installation folder.", DarkTheme.AccentAmber);
                return;
            }

            string localVmlinuz = Path.Combine(_snapshot.RepoRoot, "usb-os", "dist", "usb-boot-files", "boot", "vmlinuz");
            bool hasLocalStage = File.Exists(localVmlinuz);
            string dlHint = hasLocalStage
                ? "Using local usb-os\\dist\\usb-boot-files payload."
                : "No WSL2 required: pass -DownloadRelease to fetch the signed GitHub Release boot payload automatically.";

            string guideMsg =
                "Undervolty USB — Layer-0 RAM-Boot AM5 Appliance Creator\n\n" +
                dlHint + "\n\n" +
                "• Internal NVMe/SATA drives (Disk 0) are strictly blocked.\n" +
                "• To update an existing Undervolty USB while preserving UVDATA profiles/logs, use -UpdateBootOnly.\n\n" +
                "Open an elevated PowerShell 7 window listing eligible removable USB drives right now?";

            if (MessageBox.Show(this, guideMsg, "Create / Update Undervolty USB", MessageBoxButtons.YesNo, MessageBoxIcon.Information) != DialogResult.Yes)
            {
                return;
            }

            try
            {
                string dlFlag = hasLocalStage ? string.Empty : " -DownloadRelease";
                string cmdText = string.Format(
                    CultureInfo.InvariantCulture,
                    "& '{0}' -ListDrives; Write-Host ''; Write-Host 'To create a new USB (erases USB drive):' -ForegroundColor Cyan; Write-Host \"  .\\scripts\\New-UndervoltyUsb.ps1 -DiskNumber <N>{1}\" -ForegroundColor White; Write-Host 'To update ONLY UVBOOT (preserves UVDATA):' -ForegroundColor Green; Write-Host \"  .\\scripts\\New-UndervoltyUsb.ps1 -DiskNumber <N> -UpdateBootOnly{1}\" -ForegroundColor White",
                    scriptPath.Replace("'", "''"),
                    dlFlag);

                System.Diagnostics.ProcessStartInfo psi = new System.Diagnostics.ProcessStartInfo();
                psi.FileName = "pwsh.exe";
                psi.Arguments = "-NoExit -NoProfile -ExecutionPolicy Bypass -Command \"" + cmdText.Replace("\"", "\\\"") + "\"";
                psi.WorkingDirectory = _snapshot.RepoRoot;
                psi.UseShellExecute = true;
                psi.Verb = "runas";
                System.Diagnostics.Process.Start(psi);
                SetVaultStatus("Opened elevated Undervolty USB Creator console.", DarkTheme.AccentGreen);
            }
            catch (Exception ex)
            {
                SetVaultStatus("Could not launch USB Creator: " + ex.Message, DarkTheme.AccentAmber);
            }
        }

        private void OnImportProfileClicked(object sender, EventArgs e)
        {
            if (_snapshot == null) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview active — launch Undervolty normally to import profiles.", DarkTheme.AccentAmber);
                return;
            }

            List<PortableFolderCandidate> candidates = _detectedPortableFolders;
            if ((candidates == null || candidates.Count == 0) && !_portableScanStarted)
            {
                _portableScanStarted = true;
                candidates = StateService.DetectImportablePortableFolders(_snapshot.DataRoot, _snapshot.RepoRoot);
                _detectedPortableFolders = candidates;
            }

            using (ImportSourceDialog dlg = new ImportSourceDialog(candidates))
            {
                if (dlg.ShowDialog(this) != DialogResult.OK)
                {
                    return;
                }

                if (!string.IsNullOrEmpty(dlg.TransferCodeText))
                {
                    ImportFromTransferCode(dlg.TransferCodeText);
                    return;
                }

                if (string.IsNullOrEmpty(dlg.SelectedPath))
                {
                    return;
                }

                if (dlg.SelectedPath.EndsWith(".uvgpu.json", StringComparison.OrdinalIgnoreCase))
                {
                    GpuProfileImportResult gpuOnly = StateService.ImportUsbGpuProfiles(dlg.SelectedPath, _snapshot.ProfilesDir);
                    if (gpuOnly != null && gpuOnly.ImportedCount > 0)
                    {
                        SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Imported {0} GPU profile(s) into profiles\\gpu.", gpuOnly.ImportedCount), DarkTheme.AccentGreen);
                    }
                    else
                    {
                        SetVaultStatus("Could not import selected .uvgpu.json profile.", DarkTheme.AccentRed);
                    }
                    return;
                }

                string err;
                SavedProfileEntry imported = StateService.ImportProfileFromFileOrFolder(
                    dlg.SelectedPath,
                    _snapshot.ProfilesDir,
                    null,
                    out err);

                GpuProfileImportResult sideGpu = null;
                if (Directory.Exists(dlg.SelectedPath))
                {
                    sideGpu = StateService.ImportUsbGpuProfiles(dlg.SelectedPath, _snapshot.ProfilesDir);
                }

                if (imported == null)
                {
                    if (sideGpu != null && sideGpu.ImportedCount > 0)
                    {
                        SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Imported {0} GPU profile(s) into profiles\\gpu.", sideGpu.ImportedCount), DarkTheme.AccentGreen);
                        return;
                    }
                    SetVaultStatus(string.IsNullOrEmpty(err) ? "Import failed." : err, DarkTheme.AccentRed);
                    return;
                }

                FinishImportedProfile(imported, "file/folder", false);
                if (sideGpu != null && sideGpu.ImportedCount > 0)
                {
                    SetVaultStatus(
                        string.Format(CultureInfo.InvariantCulture, "Imported '{0}' + {1} GPU profile(s) into Profile Vault.", imported.Name, sideGpu.ImportedCount),
                        DarkTheme.AccentGreen);
                }
            }
        }

        private void ImportFromTransferCode(string rawCode)
        {
            if (_snapshot == null || string.IsNullOrEmpty(rawCode)) return;
            string trimmed = rawCode.Trim();

            if (trimmed.StartsWith("UV1:", StringComparison.OrdinalIgnoreCase))
            {
                SavedProfileEntry decoded;
                string decErr;
                if (!StateService.TryDecodeOfflineTransferCode(trimmed, _snapshot.LiveCpu, out decoded, out decErr) || decoded == null)
                {
                    SetVaultStatus(string.IsNullOrEmpty(decErr) ? "Invalid offline UV1:... transfer code." : decErr, DarkTheme.AccentRed);
                    return;
                }

                string saveErr;
                SavedProfileEntry saved = StateService.SaveProfileEntry(decoded, _snapshot.ProfilesDir, _snapshot.LiveCpu, out saveErr);
                if (saved == null)
                {
                    SetVaultStatus(string.IsNullOrEmpty(saveErr) ? "Could not save imported offline profile." : saveErr, DarkTheme.AccentRed);
                    return;
                }

                FinishImportedProfile(saved, "Offline Transfer Code", true);
                return;
            }

            if (_cloudBusy)
            {
                SetVaultStatus("Cloud request already in progress — please wait a moment.", DarkTheme.AccentAmber);
                return;
            }

            string profilesDir = _snapshot.ProfilesDir;
            CpuIdentity liveCpu = _snapshot.LiveCpu;
            _cloudBusy = true;
            SetVaultStatus("Claiming 8-char Cross-PC Transfer Code...", DarkTheme.AccentCyan);
            BindTab2ProfilesAndCloud();

            ThreadPool.QueueUserWorkItem(delegate
            {
                CloudVaultProfile claimed;
                string normCode;
                string claimErr;
                bool ok = StateService.ClaimProfileFromCloudCode(trimmed, out claimed, out normCode, out claimErr);

                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (IsDisposed) return;
                            _cloudBusy = false;
                            if (!ok || claimed == null)
                            {
                                BindTab2ProfilesAndCloud();
                                SetVaultStatus(string.IsNullOrEmpty(claimErr) ? "Could not claim transfer code." : claimErr, DarkTheme.AccentRed);
                                return;
                            }

                            string saveErr;
                            SavedProfileEntry saved = StateService.RestoreCloudProfileToVault(claimed, profilesDir, liveCpu, out saveErr);
                            if (saved == null)
                            {
                                BindTab2ProfilesAndCloud();
                                SetVaultStatus(string.IsNullOrEmpty(saveErr) ? "Could not save claimed profile." : saveErr, DarkTheme.AccentRed);
                                return;
                            }

                            FinishImportedProfile(saved, "Transfer Code " + normCode, true);
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void FinishImportedProfile(SavedProfileEntry imported, string sourceLabel, bool fromTransferCode)
        {
            if (imported == null || _snapshot == null) return;
            TriggerSiliconLotterySyncAsync(imported.RawState, imported.BclkMhz, _snapshot.StateDir, imported.FilePath, false);
            bool wasFresh = !_snapshot.State.HasState;
            if (wasFresh && imported.MatchesLiveCpu && !fromTransferCode)
            {
                DialogResult activateChoice = MessageBox.Show(
                    this,
                    string.Format(
                        CultureInfo.InvariantCulture,
                        "Imported '{0}' (Avg {1:F1} CO) into your Profile Vault.\n\nLoad it as your active tune now? (Nothing is applied to hardware until you approve UAC.)",
                        imported.Name,
                        imported.AvgCo),
                    "Undervolty — Activate Imported Tune?",
                    MessageBoxButtons.YesNo,
                    MessageBoxIcon.Question);
                if (activateChoice == DialogResult.Yes)
                {
                    ActivateSavedProfileAsync(imported, 0);
                    return;
                }
            }

            RefreshData(false);
            SelectTab(2);
            if (_profileVaultControl != null)
            {
                _profileVaultControl.SelectProfileById(imported.Id);
            }

            if (fromTransferCode)
            {
                if (imported.MatchesLiveCpu)
                {
                    SetVaultStatus(
                        string.Format(
                            CultureInfo.InvariantCulture,
                            "Imported '{0}' via {1} — if this is a new motherboard, start with '+2 Safe' for VRM differences!",
                            imported.Name,
                            sourceLabel),
                        DarkTheme.AccentGreen);
                }
                else
                {
                    SetVaultStatus(
                        string.Format(
                            CultureInfo.InvariantCulture,
                            "Imported '{0}' via {1} (Other CPU) — click 'View / QR' to inspect BIOS values or phone QR.",
                            imported.Name,
                            sourceLabel),
                        DarkTheme.AccentCyan);
                }
            }
            else
            {
                SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Imported '{0}' into Profile Vault.", imported.Name), DarkTheme.AccentGreen);
            }
        }

        private void OnViewSelectedProfileClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || _profileVaultControl == null) return;
            SavedProfileEntry sel = _profileVaultControl.SelectedProfile;
            if (sel == null)
            {
                SetVaultStatus("Select a saved profile first to view BIOS values or QR.", DarkTheme.AccentAmber);
                return;
            }
            OpenProfileInspector(sel, false);
        }

        private void OpenProfileInspector(SavedProfileEntry profile, bool allowSaveToProfiles)
        {
            if (profile == null) return;
            string initVendor = (_snapshot != null && _snapshot.BiosGuide != null && !string.IsNullOrEmpty(_snapshot.BiosGuide.Vendor))
                ? _snapshot.BiosGuide.Vendor
                : ((_snapshot != null && _snapshot.LiveCpu != null) ? _snapshot.LiveCpu.MbVendor : "ASUS");

            bool canSave = allowSaveToProfiles && _snapshot != null && !_snapshot.State.IsSampleShowcase;
            Func<SavedProfileEntry, string> saveCallback = null;
            if (canSave)
            {
                saveCallback = delegate(SavedProfileEntry p)
                {
                    string err;
                    SavedProfileEntry saved = StateService.SaveProfileEntry(p, _snapshot.ProfilesDir, _snapshot.LiveCpu, out err);
                    if (saved == null)
                    {
                        return string.IsNullOrEmpty(err) ? "Could not save profile to vault." : err;
                    }
                    RefreshData(false);
                    SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Saved '{0}' from Tune History into Profile Vault.", saved.Name), DarkTheme.AccentGreen);
                    return string.Empty;
                };
            }

            using (ProfileInspectorDialog dlg = new ProfileInspectorDialog(profile, initVendor, canSave, saveCallback))
            {
                dlg.ShowDialog(this);
            }
        }

        private void OnExportSelectedProfileClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || _profileVaultControl == null) return;
            SavedProfileEntry sel = _profileVaultControl.SelectedProfile;
            if (sel == null)
            {
                SetVaultStatus("Select a profile row first to export.", DarkTheme.AccentAmber);
                return;
            }
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview profiles cannot be exported.", DarkTheme.AccentAmber);
                return;
            }

            using (SaveFileDialog sfd = new SaveFileDialog())
            {
                sfd.Title = "Export Undervolty Profile";
                sfd.Filter = "Undervolty Profile (*.uvprofile.json)|*.uvprofile.json|JSON Files (*.json)|*.json";
                sfd.FileName = sel.Id + ".uvprofile.json";
                if (sfd.ShowDialog(this) != DialogResult.OK || string.IsNullOrEmpty(sfd.FileName))
                {
                    return;
                }

                string err;
                if (StateService.ExportSavedProfile(_snapshot.ProfilesDir, sel.Id, sfd.FileName, out err))
                {
                    SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Exported '{0}' to {1}.", sel.Name, Path.GetFileName(sfd.FileName)), DarkTheme.AccentGreen);
                }
                else
                {
                    SetVaultStatus(string.IsNullOrEmpty(err) ? "Export failed." : err, DarkTheme.AccentRed);
                }
            }
        }

        private void OnProfileRowActionClicked(object sender, SavedProfileActionEventArgs e)
        {
            if (e == null || e.Profile == null || _snapshot == null) return;
            if (e.Action == SavedProfileRowAction.View)
            {
                OpenProfileInspector(e.Profile, false);
                return;
            }
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview active — run or import a tune to manage profiles.", DarkTheme.AccentAmber);
                return;
            }

            if (e.Action == SavedProfileRowAction.Load)
            {
                ActivateSavedProfileAsync(e.Profile, 0);
            }
            else if (e.Action == SavedProfileRowAction.LoadSafePlus2)
            {
                ActivateSavedProfileAsync(e.Profile, 2);
            }
            else if (e.Action == SavedProfileRowAction.Delete)
            {
                DialogResult res = MessageBox.Show(
                    this,
                    string.Format(CultureInfo.InvariantCulture, "Delete local saved profile '{0}'?\n\n(Your active state.json and any Cloud Vault backups are not affected.)", e.Profile.Name),
                    "Delete Saved Profile",
                    MessageBoxButtons.YesNo,
                    MessageBoxIcon.Warning);
                if (res != DialogResult.Yes) return;

                string err;
                if (StateService.DeleteSavedProfile(_snapshot.ProfilesDir, e.Profile.Id, out err))
                {
                    RefreshData(false);
                    SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Deleted local profile '{0}'.", e.Profile.Name), DarkTheme.AccentAmber);
                }
                else
                {
                    SetVaultStatus(string.IsNullOrEmpty(err) ? "Delete failed." : err, DarkTheme.AccentRed);
                }
            }
        }

        private void ActivateSavedProfileAsync(SavedProfileEntry profile, int addSafetyMargin)
        {
            string repoRoot = _snapshot.RepoRoot;
            string stateDir = _snapshot.StateDir;
            string profilesDir = _snapshot.ProfilesDir;
            CpuIdentity liveCpu = _snapshot.LiveCpu;
            string profId = profile.Id;
            string profName = profile.Name;

            SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Loading '{0}' (Safety +{1}) and syncing reports...", profName, addSafetyMargin), DarkTheme.AccentCyan);
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool ok = StateService.ActivateSavedProfile(repoRoot, stateDir, profilesDir, profId, addSafetyMargin, false, liveCpu, true, out err);
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (ok)
                            {
                                RefreshData(true);
                                SetVaultStatus(
                                    IsExpertMode()
                                        ? string.Format(CultureInfo.InvariantCulture, "Loaded '{0}' (Safety +{1}) — open Active Curve & Safety to apply live.", profName, addSafetyMargin)
                                        : string.Format(CultureInfo.InvariantCulture, "✓ Loaded '{0}' — open My Curve to apply to your CPU.", profName),
                                    DarkTheme.AccentGreen);
                            }
                            else
                            {
                                SetVaultStatus(string.IsNullOrEmpty(err) ? "Profile load failed." : err, DarkTheme.AccentRed);
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void OnToggleCloudConsentClicked(object sender, EventArgs e)
        {
            if (_snapshot == null) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview active — consent toggle applies to real installs.", DarkTheme.AccentAmber);
                return;
            }
            bool currentlyOptedIn = _snapshot.TelemetryConsent != null && _snapshot.TelemetryConsent.OptedIn;
            bool next = !currentlyOptedIn;
            try
            {
                StateService.SaveTelemetryConsent(_snapshot.StateDir, next, "TrayApp_CloudVault");
                if (next)
                {
                    lock (_telemetrySyncLock)
                    {
                        _telemetrySubmittedKeys.Clear();
                    }
                }
                RefreshData(false);
                if (next)
                {
                    TryAutoSyncLoadedStateSiliconLotteryAsync();
                    if (_snapshot.SavedProfiles != null)
                    {
                        for (int i = 0; i < _snapshot.SavedProfiles.Count; i++)
                        {
                            SavedProfileEntry sp = _snapshot.SavedProfiles[i];
                            if (sp != null && sp.MatchesLiveCpu && sp.RawState != null)
                            {
                                TriggerSiliconLotterySyncAsync(sp.RawState, sp.BclkMhz, _snapshot.StateDir, sp.FilePath, false);
                            }
                        }
                    }
                }
                if (next && !IsExpertMode() && !_cloudBusy)
                {
                    int unsynced = 0;
                    for (int i = 0; i < _snapshot.SavedProfiles.Count; i++)
                    {
                        if (_snapshot.SavedProfiles[i].MatchesLiveCpu && string.IsNullOrEmpty(_snapshot.SavedProfiles[i].CloudSyncedUtc))
                        {
                            unsynced++;
                        }
                    }
                    if (unsynced > 0)
                    {
                        SetVaultStatus("Automatic Cloud Backup enabled — backing up saved tunes...", DarkTheme.AccentCyan);
                        StartBackgroundCloudSyncAllMatching();
                        return;
                    }
                }
                SetVaultStatus(
                    next
                        ? "Cloud Backup Consent enabled — saved tunes back up automatically."
                        : "Cloud Backup turned off — app stays 100% local.",
                    next ? DarkTheme.AccentGreen : DarkTheme.AccentAmber);
            }
            catch (Exception ex)
            {
                SetVaultStatus("Failed to save consent: " + ex.Message, DarkTheme.AccentRed);
            }
        }

        private void OpenSimpleCloudRestoreDialog()
        {
            if (_snapshot == null) return;
            using (CloudRestoreDialog dlg = new CloudRestoreDialog(_fetchedCloudProfiles, _hasQueriedCloud, _snapshot.State.IsSampleShowcase))
            {
                DialogResult res = dlg.ShowDialog(this);
                if (dlg.DidQueryCloud)
                {
                    _hasQueriedCloud = true;
                    _fetchedCloudProfiles = dlg.LatestFetchedProfiles ?? new List<CloudVaultProfile>();
                    BindTab2ProfilesAndCloud();
                }
                if (res == DialogResult.OK && dlg.SelectedProfile != null)
                {
                    OnCloudBackupRestoreClicked(this, new CloudRestoreEventArgs(dlg.SelectedProfile, dlg.SelectedSafetyMargin));
                }
            }
        }

        private void StartBackgroundCloudSyncAllMatching()
        {
            if (_snapshot == null || _cloudBusy) return;
            List<SavedProfileEntry> toSync = new List<SavedProfileEntry>();
            for (int i = 0; i < _snapshot.SavedProfiles.Count; i++)
            {
                if (_snapshot.SavedProfiles[i].MatchesLiveCpu)
                {
                    toSync.Add(_snapshot.SavedProfiles[i]);
                }
            }
            if (toSync.Count == 0) return;

            _cloudBusy = true;
            string profilesDir = _snapshot.ProfilesDir;
            BindTab2ProfilesAndCloud();

            ThreadPool.QueueUserWorkItem(delegate
            {
                int okCount = 0;
                string lastErr = string.Empty;
                CloudVaultLookupResult lookup = null;
                try
                {
                    string hash = StateService.ComputeCloudVaultHash();
                    for (int i = 0; i < toSync.Count; i++)
                    {
                        CloudVaultOperationResult r = StateService.SaveProfileToCloudVault(toSync[i], hash, profilesDir);
                        if (r.Ok) okCount++;
                        else lastErr = r.Error;
                    }
                    lookup = okCount > 0 ? StateService.LookupCloudVaultProfiles(hash) : null;
                }
                catch (Exception ex)
                {
                    lastErr = string.IsNullOrEmpty(ex.Message) ? "Cloud backup failed unexpectedly." : ex.Message;
                }
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (IsDisposed) return;
                            _cloudBusy = false;
                            if (lookup != null && lookup.Ok)
                            {
                                _fetchedCloudProfiles = lookup.Profiles ?? new List<CloudVaultProfile>();
                                _hasQueriedCloud = true;
                            }
                            RefreshData(false);
                            if (okCount == toSync.Count)
                            {
                                SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Backed up {0} tune(s) to Cloud Backup.", okCount), DarkTheme.AccentGreen);
                            }
                            else
                            {
                                SetVaultStatus(string.IsNullOrEmpty(lastErr) ? "Cloud backup finished with warnings." : lastErr, DarkTheme.AccentAmber);
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void TriggerCloudLookupAsync()
        {
            if (_snapshot == null || _cloudBusy) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview active — showing 3 sample cloud backups.", DarkTheme.AccentCyan);
                return;
            }

            _cloudBusy = true;
            SetVaultStatus("Querying Cloudflare Cloud Vault for this Motherboard + CPU...", DarkTheme.AccentCyan);
            BindTab2ProfilesAndCloud();

            ThreadPool.QueueUserWorkItem(delegate
            {
                string hash = StateService.ComputeCloudVaultHash();
                CloudVaultLookupResult lookup = StateService.LookupCloudVaultProfiles(hash);
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            _cloudBusy = false;
                            _hasQueriedCloud = true;
                            if (lookup.Ok)
                            {
                                _fetchedCloudProfiles = lookup.Profiles ?? new List<CloudVaultProfile>();
                                SetVaultStatus(
                                    _fetchedCloudProfiles.Count > 0
                                        ? string.Format(CultureInfo.InvariantCulture, "Found {0} cloud backup(s) for this Motherboard + CPU!", _fetchedCloudProfiles.Count)
                                        : "No cloud backups found yet for this Motherboard + CPU.",
                                    _fetchedCloudProfiles.Count > 0 ? DarkTheme.AccentGreen : DarkTheme.TextSecondary);
                            }
                            else
                            {
                                SetVaultStatus(lookup.Error, DarkTheme.AccentAmber);
                            }
                            BindTab2ProfilesAndCloud();
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void SyncSingleProfileToCloudAsync(SavedProfileEntry profile)
        {
            if (_snapshot == null || profile == null || _cloudBusy) return;
            if (!profile.MatchesLiveCpu)
            {
                SetVaultStatus("Saved locally — cloud sync skipped because profile CPU differs from live CPU.", DarkTheme.AccentAmber);
                return;
            }
            _cloudBusy = true;
            string profilesDir = _snapshot.ProfilesDir;
            BindTab2ProfilesAndCloud();

            ThreadPool.QueueUserWorkItem(delegate
            {
                string hash = StateService.ComputeCloudVaultHash();
                CloudVaultOperationResult res = StateService.SaveProfileToCloudVault(profile, hash, profilesDir);
                CloudVaultLookupResult lookup = res.Ok ? StateService.LookupCloudVaultProfiles(hash) : null;
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            _cloudBusy = false;
                            if (res.Ok)
                            {
                                if (lookup != null && lookup.Ok)
                                {
                                    _fetchedCloudProfiles = lookup.Profiles ?? new List<CloudVaultProfile>();
                                    _hasQueriedCloud = true;
                                }
                                RefreshData(false);
                                SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Synced '{0}' to Cloud Vault.", profile.Name), DarkTheme.AccentGreen);
                            }
                            else
                            {
                                SetVaultStatus(res.Error, DarkTheme.AccentAmber);
                                BindTab2ProfilesAndCloud();
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void OnSyncAllProfilesToCloudClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || _cloudBusy) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview active — real profiles sync after opt-in.", DarkTheme.AccentAmber);
                return;
            }

            bool optedIn = _snapshot.TelemetryConsent != null && _snapshot.TelemetryConsent.OptedIn;
            if (!optedIn)
            {
                DialogResult confirm = MessageBox.Show(
                    this,
                    "Enable anonymous Cloud Profile Vault backup?\n\nOnly your named CO profiles, hardware CPU/PBO specs, and a one-way SHA-256 hash of your Motherboard + CPU are uploaded (zero usernames, zero local paths, zero IP logging).",
                    "Undervolty — Opt In to Cloud Profile Vault",
                    MessageBoxButtons.YesNo,
                    MessageBoxIcon.Question);
                if (confirm != DialogResult.Yes) return;
                StateService.SaveTelemetryConsent(_snapshot.StateDir, true, "TrayApp_CloudSyncAll");
            }

            List<SavedProfileEntry> toSync = new List<SavedProfileEntry>();
            for (int i = 0; i < _snapshot.SavedProfiles.Count; i++)
            {
                if (_snapshot.SavedProfiles[i].MatchesLiveCpu)
                {
                    toSync.Add(_snapshot.SavedProfiles[i]);
                }
            }
            if (toSync.Count == 0)
            {
                SetVaultStatus("No saved profiles matching this CPU to sync.", DarkTheme.AccentAmber);
                return;
            }

            _cloudBusy = true;
            string profilesDir = _snapshot.ProfilesDir;
            SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Syncing {0} profile(s) to Cloud Vault...", toSync.Count), DarkTheme.AccentCyan);
            BindTab2ProfilesAndCloud();

            ThreadPool.QueueUserWorkItem(delegate
            {
                string hash = StateService.ComputeCloudVaultHash();
                int okCount = 0;
                string lastErr = string.Empty;
                for (int i = 0; i < toSync.Count; i++)
                {
                    CloudVaultOperationResult r = StateService.SaveProfileToCloudVault(toSync[i], hash, profilesDir);
                    if (r.Ok) okCount++;
                    else lastErr = r.Error;
                }
                CloudVaultLookupResult lookup = okCount > 0 ? StateService.LookupCloudVaultProfiles(hash) : null;

                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            _cloudBusy = false;
                            if (lookup != null && lookup.Ok)
                            {
                                _fetchedCloudProfiles = lookup.Profiles ?? new List<CloudVaultProfile>();
                                _hasQueriedCloud = true;
                            }
                            RefreshData(false);
                            if (okCount == toSync.Count)
                            {
                                SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Synced {0} profile(s) to Cloudflare Cloud Vault.", okCount), DarkTheme.AccentGreen);
                            }
                            else if (okCount > 0)
                            {
                                SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Synced {0}/{1} profiles ({2}).", okCount, toSync.Count, lastErr), DarkTheme.AccentAmber);
                            }
                            else
                            {
                                SetVaultStatus(string.IsNullOrEmpty(lastErr) ? "Cloud sync failed." : lastErr, DarkTheme.AccentAmber);
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void OnDeleteCloudDataClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || _cloudBusy) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview active — no live cloud data affected.", DarkTheme.AccentAmber);
                return;
            }

            DialogResult confirm = MessageBox.Show(
                this,
                "Permanently delete ALL Cloud Profile Vault backups stored for this Motherboard + CPU hash?\n\n(Your local profiles on this PC will remain intact.)",
                "Delete Cloud Vault Backups",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Warning);
            if (confirm != DialogResult.Yes) return;

            _cloudBusy = true;
            string profilesDir = _snapshot.ProfilesDir;
            CpuIdentity liveCpu = _snapshot.LiveCpu;
            SetVaultStatus("Deleting Cloud Vault backups for this hardware...", DarkTheme.AccentAmber);
            BindTab2ProfilesAndCloud();

            ThreadPool.QueueUserWorkItem(delegate
            {
                string hash = StateService.ComputeCloudVaultHash();
                CloudVaultOperationResult res = StateService.DeleteCloudVaultProfiles(hash, null, true);
                if (res.Ok)
                {
                    StateService.ClearLocalCloudSyncTimestampsForLiveCpu(profilesDir, liveCpu);
                }
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            _cloudBusy = false;
                            if (res.Ok)
                            {
                                _fetchedCloudProfiles.Clear();
                                _hasQueriedCloud = true;
                                RefreshData(false);
                                SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Deleted {0} cloud backup(s) from Cloudflare.", res.AffectedCount), DarkTheme.AccentGreen);
                            }
                            else
                            {
                                SetVaultStatus(res.Error, DarkTheme.AccentRed);
                                BindTab2ProfilesAndCloud();
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void OnCloudBackupRestoreClicked(object sender, CloudRestoreEventArgs e)
        {
            if (e == null || e.Profile == null || _snapshot == null || _cloudBusy) return;
            if (_snapshot.State.IsSampleShowcase)
            {
                SetVaultStatus("Sample preview active — restore works on live installs.", DarkTheme.AccentAmber);
                return;
            }

            DialogResult confirm = MessageBox.Show(
                this,
                string.Format(
                    CultureInfo.InvariantCulture,
                    "Restore '{0}' (Avg {1:F1} CO) from Cloud Vault into your local Profile Vault and load it with +{2} Safety Margin?\n\nNothing is applied to your CPU until you click 'Apply Undervolt' (or turn on 'Apply on Startup') and approve UAC.",
                    e.Profile.ProfileLabel,
                    e.Profile.AvgFinalCo,
                    e.AddSafetyMargin),
                "Restore Cloud Backup",
                MessageBoxButtons.YesNo,
                MessageBoxIcon.Question);
            if (confirm != DialogResult.Yes) return;

            string repoRoot = _snapshot.RepoRoot;
            string stateDir = _snapshot.StateDir;
            string profilesDir = _snapshot.ProfilesDir;
            CpuIdentity liveCpu = _snapshot.LiveCpu;
            CloudVaultProfile target = e.Profile;
            int margin = e.AddSafetyMargin;

            _cloudBusy = true;
            SetVaultStatus(string.Format(CultureInfo.InvariantCulture, "Restoring '{0}' (+{1} safe)...", target.ProfileLabel, margin), DarkTheme.AccentCyan);
            BindTab2ProfilesAndCloud();

            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                SavedProfileEntry restored = StateService.RestoreCloudVaultProfile(
                    target,
                    repoRoot,
                    stateDir,
                    profilesDir,
                    true,
                    margin,
                    liveCpu,
                    true,
                    out err);
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            _cloudBusy = false;
                            if (restored != null && string.IsNullOrEmpty(err))
                            {
                                RefreshData(true);
                                SetVaultStatus(
                                    string.Format(CultureInfo.InvariantCulture, "Restored '{0}' (+{1} safe) — apply live on Tab 1 when ready.", restored.Name, margin),
                                    DarkTheme.AccentGreen);
                            }
                            else if (restored != null)
                            {
                                RefreshData(false);
                                SetVaultStatus(err, DarkTheme.AccentAmber);
                            }
                            else
                            {
                                SetVaultStatus(string.IsNullOrEmpty(err) ? "Cloud restore failed." : err, DarkTheme.AccentRed);
                                BindTab2ProfilesAndCloud();
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void BindTab3BiosAndHistory()
        {
            if (_snapshot == null) return;
            UndervoltyState st = _snapshot.State;
            BiosGuideInfo guide = _snapshot.BiosGuide;
            HardwareAdvisorReport adv = _snapshot.AdvisorReport ?? HardwareAdvisor.BuildReport(_snapshot, _uiPrefs, false);
            bool isCpuMismatchTab3 = StateService.IsCpuMismatchWithSavedState(_snapshot);

            string boardName = !isCpuMismatchTab3 && !string.IsNullOrEmpty(st.Hardware.MbName)
                ? st.Hardware.MbName
                : (adv != null && !string.IsNullOrEmpty(adv.MbName) ? adv.MbName
                    : (_snapshot.LiveCpu != null && !string.IsNullOrEmpty(_snapshot.LiveCpu.MbName) ? _snapshot.LiveCpu.MbName : "AM5 Motherboard"));
            string biosVerTab3 = !isCpuMismatchTab3 && !string.IsNullOrEmpty(st.Hardware.BiosVersion)
                ? st.Hardware.BiosVersion
                : (_snapshot.LiveCpu != null && !string.IsNullOrEmpty(_snapshot.LiveCpu.BiosVersion) ? _snapshot.LiveCpu.BiosVersion : "Auto");
            double capTempTab3 = isCpuMismatchTab3
                ? (_snapshot.LiveCpu != null && _snapshot.LiveCpu.IsX3d
                    ? (string.Equals(_snapshot.LiveCpu.ArchGeneration, "Zen4", StringComparison.OrdinalIgnoreCase) ? 87.0 : 90.0)
                    : 92.0)
                : st.Hardware.EffectiveMaxTempC;
            string boardLine = string.Format(
                CultureInfo.InvariantCulture,
                "{0}  •  BIOS {1}  •  Thermal Cap {2:F0}°C",
                boardName,
                biosVerTab3,
                capTempTab3);

            bool isCompletedTab3 = !isCpuMismatchTab3 && st.HasState && string.Equals(st.Status, "COMPLETED", StringComparison.OrdinalIgnoreCase);
            bool hasVerifiedCo = !isCpuMismatchTab3 && (isCompletedTab3 || st.IsSampleShowcase) && st.Cores.Count > 0;
            string coSummaryText;
            string pboSummaryText;

            if (hasVerifiedCo)
            {
                int[] offsets = new int[st.Cores.Count];
                StringBuilder compact = new StringBuilder();
                for (int i = 0; i < st.Cores.Count; i++)
                {
                    CoreRecord c = st.Cores[i];
                    offsets[i] = c.FinalRecommendedCo;
                    if (st.Cores.Count > 8 && i == 8) compact.Append('\n');
                    else if (i > 0) compact.Append("  ");
                    compact.AppendFormat(CultureInfo.InvariantCulture, "C{0}:{1}", c.LogicalCore, StateService.FormatSigned(c.FinalRecommendedCo));
                }
                coSummaryText = compact.ToString();
                if (adv != null && adv.HasThermalPptCap && ((_uiPrefs != null && _uiPrefs.IgnoreThermalPptCapOnApply) || adv.ThermalPptCapBypassed))
                {
                    pboSummaryText = "PBO: Motherboard / Auto (Thermal PPT cap unlocked)";
                }
                else if (st.PboEnvelope.Ppt.HasValue && st.PboEnvelope.Ppt.Value > 0)
                {
                    int tdcVal = st.PboEnvelope.Tdc.HasValue ? st.PboEnvelope.Tdc.Value : 0;
                    int edcVal = st.PboEnvelope.Edc.HasValue ? st.PboEnvelope.Edc.Value : 0;
                    pboSummaryText = string.Format(
                        CultureInfo.InvariantCulture,
                        "PBO: {0}  •  PPT {1}W  •  TDC {2}  •  EDC {3}",
                        st.PboEnvelope.Mode,
                        st.PboEnvelope.Ppt.Value,
                        tdcVal > 0 ? (tdcVal.ToString(CultureInfo.InvariantCulture) + "A") : "Auto",
                        edcVal > 0 ? (edcVal.ToString(CultureInfo.InvariantCulture) + "A") : "Auto");
                }
                else
                {
                    pboSummaryText = "PBO: " + (string.IsNullOrEmpty(st.PboEnvelope.Mode) ? "Motherboard / Auto" : st.PboEnvelope.Mode);
                }
                if (st.CurveShaperTuned && !string.IsNullOrEmpty(st.CurveShaperSpec))
                {
                    pboSummaryText += "  •  CS: " + st.CurveShaperSpec;
                }

                Dictionary<string, object> qrRawState = new Dictionary<string, object>();
                Dictionary<string, object> qrHw = new Dictionary<string, object>();
                qrHw["effectiveMaxTempC"] = st.Hardware.EffectiveMaxTempC;
                qrRawState["hardware"] = qrHw;
                if (st.CurveShaperTuned && !string.IsNullOrEmpty(st.CurveShaperSpec))
                {
                    Dictionary<string, object> qrCs = new Dictionary<string, object>();
                    qrCs["tuned"] = true;
                    qrCs["spec"] = st.CurveShaperSpec;
                    qrRawState["curveShaper"] = qrCs;
                }
                SavedProfileEntry qrProf = new SavedProfileEntry
                {
                    Name = !string.IsNullOrEmpty(st.ActiveProfileName)
                        ? st.ActiveProfileName
                        : (!string.IsNullOrEmpty(st.ProfileName) ? st.ProfileName : "Active Tune"),
                    CpuName = st.Hardware.CpuName,
                    BclkMhz = st.Hardware.BclkMhz,
                    PhysicalCores = st.Cores.Count,
                    Ccds = st.Hardware.Ccds,
                    PboPpt = st.PboEnvelope.Ppt,
                    CoSummary = st.CoSummary,
                    RawState = qrRawState
                };
                if (string.IsNullOrEmpty(qrProf.CoSummary))
                {
                    StringBuilder qrCoSb = new StringBuilder();
                    for (int i = 0; i < offsets.Length; i++)
                    {
                        if (i > 0) qrCoSb.Append(',');
                        qrCoSb.AppendFormat(CultureInfo.InvariantCulture, "{0}:{1}", i, offsets[i]);
                    }
                    qrProf.CoSummary = qrCoSb.ToString();
                }
                _currentQrPayload = StateService.BuildAnywhereBiosQrUrl(
                    qrProf,
                    StateService.NormalizeBiosVendorCode(guide.Vendor),
                    string.Empty);
                _qrDisplay.SetPayload(_currentQrPayload);
                _lblQrCaption.Text = IsExpertMode()
                    ? "Scan for BIOS steps & final CO values"
                    : "Works on your phone even after restarting";
                _btnCopyBios.Enabled = true;
                _btnCopyQrUrl.Text = "Copy Phone Link";
                _btnCopyQrUrl.Enabled = true;
            }
            else
            {
                coSummaryText = "Complete a tune to populate per-core CO values.";
                pboSummaryText = "Scan the Phone BIOS Pocket QR for pre-flight setup steps.";
                bool useLanTab3 = st.IsSampleShowcase || StateService.IsLocalPortOpenCached(8484, 50);
                if (useLanTab3)
                {
                    string lanIp = st.IsSampleShowcase ? "192.168.1.66" : StateService.ResolveLocalLanIPv4();
                    string lanBase = StateService.BuildLanDashboardUrl(lanIp, 8484);
                    _currentQrPayload = HardwareAdvisor.BuildBiosPocketQrPayload(_snapshot, adv, lanBase);
                }
                else
                {
                    _currentQrPayload = HardwareAdvisor.BuildAnywhereBiosSetupQrUrl(adv);
                }
                _qrDisplay.SetPayload(_currentQrPayload);
                bool isUrl = !string.IsNullOrEmpty(_currentQrPayload) && _currentQrPayload.StartsWith("http", StringComparison.OrdinalIgnoreCase);
                _lblQrCaption.Text = isUrl
                    ? (IsExpertMode() ? "Scan for live mobile BIOS Pocket Guide" : "Opens BIOS guide on your phone")
                    : "Scan for offline BIOS checklist";
                _btnCopyBios.Enabled = false;
                _btnCopyQrUrl.Text = isUrl ? "Copy Phone Link" : "Copy Checklist";
                _btnCopyQrUrl.Enabled = !string.IsNullOrEmpty(_currentQrPayload);
            }

            if (_biosBreadcrumbCard != null)
            {
                _biosBreadcrumbCard.SetData(guide, boardLine, coSummaryText, pboSummaryText, hasVerifiedCo);
                _biosBreadcrumbCard.SetSimpleGuideData(st.Cores, adv, !IsExpertMode());
            }
            if (_am5UnlocksControl != null)
            {
                _am5UnlocksControl.SetReport(adv);
            }
            if (_lblTab3BottomHw != null)
            {
                string hwCpu = FormatShortCpuName(adv != null ? adv.CpuName : st.Hardware.CpuName);
                _lblTab3BottomHw.Text = string.Format(CultureInfo.InvariantCulture, "{0}  •  {1}", hwCpu, boardName);
            }
            if (_btnTab3ShowUnlocks != null)
            {
                _btnTab3ShowUnlocks.Text = "Platform & BIOS";
            }
            if (_btnTab3ShowHistory != null)
            {
                int histCount = _snapshot.RunHistory != null ? _snapshot.RunHistory.Count : 0;
                _btnTab3ShowHistory.Text = histCount > 0
                    ? string.Format(CultureInfo.InvariantCulture, "Tune History ({0})", histCount)
                    : "Tune History";
            }

            string dashPath = Path.Combine(_snapshot != null && !string.IsNullOrEmpty(_snapshot.ReportsDir) ? _snapshot.ReportsDir : Path.Combine(_repoRoot, "reports"), "dashboard.html");
            _btnOpenOfflineReport.Enabled = File.Exists(dashPath);
            _historyControl.SetEntries(_snapshot.RunHistory);
        }

        private void UpdateTransientBannerLayout()
        {
            if (_transientInstallBanner == null || _snapshot == null) return;
            if (_isGuidedSetupVisible)
            {
                bool hidAny = _transientInstallBanner.Visible || (_usbImportBanner != null && _usbImportBanner.Visible);
                _transientInstallBanner.Visible = false;
                if (_usbImportBanner != null) _usbImportBanner.Visible = false;
                _usbBannerActive = false;
                if (hidAny && _rootPanel != null)
                {
                    _rootPanel.Invalidate(true);
                    if (_rootPanel.IsHandleCreated)
                    {
                        NativeMethods.ForceRedrawTree(_rootPanel.Handle, Visible);
                    }
                }
                return;
            }
            bool prevTransient = _transientInstallBanner.Visible;
            bool prevUsb = _usbImportBanner != null && _usbImportBanner.Visible;
            bool showTransient = _snapshot.IsRunningFromTransientFolder && !_allowSampleFallback;
            bool showUsb = _detectedUsbTune != null &&
                _detectedUsbTune.MatchesLiveCpu &&
                (_usbBannerTestOverride || (!_allowSampleFallback && !_snapshot.State.IsSampleShowcase));
            _usbBannerActive = showUsb;

            if (showUsb && _lblUsbBanner != null)
            {
                string driveDisp = string.IsNullOrEmpty(_detectedUsbTune.DriveRoot) ? "USB" : _detectedUsbTune.DriveRoot;
                string cpuDisp = string.IsNullOrEmpty(_detectedUsbTune.ShortCpuName) ? _detectedUsbTune.CpuName : _detectedUsbTune.ShortCpuName;
                string csSuffix = string.IsNullOrEmpty(_detectedUsbTune.CurveShaperSpec) ? string.Empty : " • +Curve Shaper";
                _lblUsbBanner.Text = string.Format(
                    CultureInfo.InvariantCulture,
                    "New Undervolty USB Tune Found on {0} ({1} • {2} • Avg {3:+0.0;-0.0;0.0} CO{4})",
                    driveDisp,
                    cpuDisp,
                    _detectedUsbTune.ProfileName,
                    _detectedUsbTune.AvgCo,
                    csSuffix);
            }

            int nextY = 120;
            if (showTransient)
            {
                _transientInstallBanner.Location = new Point(20, nextY);
                nextY += 48;
            }
            _transientInstallBanner.Visible = showTransient;

            if (_usbImportBanner != null)
            {
                if (showUsb)
                {
                    _usbImportBanner.Location = new Point(20, nextY);
                    nextY += 48;
                }
                _usbImportBanner.Visible = showUsb;
            }

            int visibleCount = (showTransient ? 1 : 0) + (showUsb ? 1 : 0);
            int tabY = 122 + (visibleCount * 48);
            int targetH = 720 + (visibleCount * 48);
            bool tabMoved = (_tab0Panel.Top != tabY);
            bool sizeChanged = (_rootPanel.Height != targetH || ClientSize.Height != targetH);
            if (tabMoved)
            {
                _tab0Panel.Location = new Point(20, tabY);
                _tab1Panel.Location = new Point(20, tabY);
                _tab2Panel.Location = new Point(20, tabY);
                _tab3Panel.Location = new Point(20, tabY);
                if (_tabGpuPanel != null) _tabGpuPanel.Location = new Point(20, tabY);
            }
            if (sizeChanged)
            {
                _rootPanel.Size = new Size(1080, targetH);
                ClientSize = new Size(1080, targetH);
            }
            if (tabMoved || sizeChanged || (prevTransient != showTransient) || (prevUsb != showUsb))
            {
                _rootPanel.Invalidate(true);
                if (_rootPanel.IsHandleCreated)
                {
                    NativeMethods.ForceRedrawTree(_rootPanel.Handle, Visible);
                }
            }
        }

        private void TriggerUsbDriveScanAsync()
        {
            if (_allowSampleFallback || _usbBannerTestOverride || !string.IsNullOrEmpty(_stateDirOverride)) return;
            if (_snapshot == null || _snapshot.State == null || _snapshot.State.IsSampleShowcase) return;

            ulong nowTick = NativeMethods.GetTickCount64();
            if (_lastUsbScanTick != 0 && (nowTick - _lastUsbScanTick) < 8000UL) return;
            if (Interlocked.CompareExchange(ref _usbScanInFlight, 1, 0) != 0) return;
            _lastUsbScanTick = nowTick;

            CpuIdentity liveCpuCopy = StateService.CloneCpuIdentity(_snapshot.LiveCpu);
            string stateDir = _snapshot.StateDir;
            UndervoltyState activeState = _snapshot.State;

            ThreadPool.QueueUserWorkItem(delegate
            {
                UsbTuneCandidate bestMatch = null;
                try
                {
                    List<UsbTuneCandidate> found = StateService.DetectCompletedUsbTunes(liveCpuCopy, stateDir, activeState, null);
                    for (int i = 0; i < found.Count; i++)
                    {
                        if (found[i].MatchesLiveCpu)
                        {
                            bestMatch = found[i];
                            break;
                        }
                    }
                }
                catch
                {
                }
                finally
                {
                    Interlocked.Exchange(ref _usbScanInFlight, 0);
                }

                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (IsDisposed || _usbBannerTestOverride) return;
                            string prevKey = _detectedUsbTune != null ? _detectedUsbTune.FingerprintKey : string.Empty;
                            string nextKey = bestMatch != null ? bestMatch.FingerprintKey : string.Empty;
                            if (!string.Equals(prevKey, nextKey, StringComparison.Ordinal))
                            {
                                _detectedUsbTune = bestMatch;
                                UpdateTransientBannerLayout();
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void OnUsbDismissClicked(object sender, EventArgs e)
        {
            if (_snapshot != null && _detectedUsbTune != null)
            {
                StateService.MarkUsbTuneHandled(_snapshot.StateDir, _detectedUsbTune.FingerprintKey);
            }
            _detectedUsbTune = null;
            _usbBannerTestOverride = false;
            UpdateTransientBannerLayout();
            SetStatusMessage("Dismissed USB tune prompt — you can still import it anytime from Profiles.", DarkTheme.TextSecondary);
        }

        private void OnUsbImportApplyClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || _detectedUsbTune == null) return;
            UsbTuneCandidate cand = _detectedUsbTune;
            string err;
            SavedProfileEntry imported = StateService.ImportProfileFromFileOrFolder(
                cand.SourceFilePath,
                _snapshot.ProfilesDir,
                string.Empty,
                out err);
            if (imported == null)
            {
                SetStatusMessage("USB import failed: " + (string.IsNullOrEmpty(err) ? "Could not read profile." : err), DarkTheme.AccentRed);
                return;
            }

            string usbGpuScanRoot = !string.IsNullOrEmpty(cand.UsbDataRoot) ? cand.UsbDataRoot : cand.DriveRoot;
            GpuProfileImportResult gpuRes = StateService.ImportUsbGpuProfiles(usbGpuScanRoot, _snapshot.ProfilesDir);
            int importedGpuCount = gpuRes != null ? gpuRes.ImportedCount : 0;

            StateService.MarkUsbTuneHandled(_snapshot.StateDir, cand.FingerprintKey);
            _detectedUsbTune = null;
            _usbBannerTestOverride = false;

            bool actOk = StateService.ActivateSavedProfile(
                _repoRoot,
                _snapshot.StateDir,
                _snapshot.ProfilesDir,
                imported.Id,
                0,
                false,
                _snapshot.LiveCpu,
                true,
                out err);
            if (!actOk)
            {
                UpdateTransientBannerLayout();
                TriggerSiliconLotterySyncAsync(imported.RawState, imported.BclkMhz, _snapshot.StateDir, imported.FilePath, false);
                SetStatusMessage("Imported to Profiles, but activation failed: " + (string.IsNullOrEmpty(err) ? "Unknown error." : err), DarkTheme.AccentAmber);
                return;
            }

            RefreshData(true);
            SelectTab(0);
            UpdateTransientBannerLayout();
            TriggerSiliconLotterySyncAsync(imported.RawState, imported.BclkMhz, _snapshot.StateDir, imported.FilePath, false);
            string usbStatus = importedGpuCount > 0
                ? string.Format(CultureInfo.InvariantCulture, "Imported Undervolty USB tune + {0} GPU profile(s) — applying to live CPU...", importedGpuCount)
                : "Imported Undervolty USB tune — applying to live CPU...";
            SetStatusMessage(usbStatus, DarkTheme.AccentGreen);
            if (IsHandleCreated && Visible)
            {
                NativeMethods.ForceRedrawTree(Handle, true);
            }
            OnApplyCurveClicked(this, EventArgs.Empty);
        }

        private string BuildTelemetrySyncSessionKey(IDictionary<string, object> rawState, double bclkOverride, string profileFilePath)
        {
            if (rawState == null) return string.Empty;
            IDictionary<string, object> hw = StateService.GetDict(rawState, "hardware");
            string cpuid = hw != null ? StateService.GetString(hw, "cpuid", string.Empty) : string.Empty;
            string prof = StateService.GetString(rawState, "profileName", "Standard");
            string comp = StateService.GetString(rawState, "completedUtc", StateService.GetString(rawState, "updatedUtc", string.Empty));
            double b = (bclkOverride >= 90.0 && bclkOverride <= 135.0) ? Math.Round(bclkOverride, 2) : 100.0;
            return string.Format(
                CultureInfo.InvariantCulture,
                "{0}|{1}|{2}|{3:F2}|{4}",
                cpuid,
                prof,
                comp,
                b,
                profileFilePath ?? string.Empty);
        }

        private void TryAutoSyncLoadedStateSiliconLotteryAsync()
        {
            if (_allowSampleFallback || !string.IsNullOrEmpty(_stateDirOverride)) return;
            if (_snapshot == null || _snapshot.State == null) return;
            if (_snapshot.TelemetryConsent == null || !_snapshot.TelemetryConsent.OptedIn) return;
            if (_snapshot.CpuMatch != null && !_snapshot.CpuMatch.Matches) return;
            if (!StateService.NeedsLiveSiliconLotterySync(_snapshot.State)) return;

            string stateDir = _snapshot.StateDir;
            double bclk = _snapshot.State.Hardware != null ? _snapshot.State.Hardware.BclkMhz : 100.0;
            string sessionKey = string.Format(
                CultureInfo.InvariantCulture,
                "state|{0}|{1}|{2}|{3:F2}",
                _snapshot.State.Hardware != null ? (_snapshot.State.Hardware.Cpuid ?? string.Empty) : string.Empty,
                _snapshot.State.ProfileName ?? string.Empty,
                _snapshot.State.CompletedUtc ?? _snapshot.State.UpdatedUtc ?? string.Empty,
                bclk);

            lock (_telemetrySyncLock)
            {
                if (_telemetrySubmittedKeys.Contains(sessionKey))
                {
                    return;
                }
                _telemetrySubmittedKeys.Add(sessionKey);
            }

            if (Interlocked.CompareExchange(ref _telemetrySyncInFlight, 1, 0) != 0)
            {
                lock (_telemetrySyncLock)
                {
                    _telemetrySubmittedKeys.Remove(sessionKey);
                }
                return;
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    string statePath = Path.Combine(stateDir, "state.json");
                    IDictionary<string, object> rawState = StateService.ParseJsonObject(StateService.ReadTextShared(statePath));
                    if (rawState == null) return;
                    SiliconLotterySyncResult res = StateService.SubmitSiliconLotteryTelemetry(rawState, bclk, stateDir, null);
                    if (res != null && res.Ok && (res.StateUpdated || res.ProfileUpdated))
                    {
                        if (!IsDisposed && IsHandleCreated)
                        {
                            BeginInvoke((Action)delegate
                            {
                                if (!IsDisposed) RefreshData(false);
                            });
                        }
                    }
                }
                catch
                {
                }
                finally
                {
                    Interlocked.Exchange(ref _telemetrySyncInFlight, 0);
                }
            });
        }

        private void TriggerSiliconLotterySyncAsync(
            IDictionary<string, object> rawState,
            double bclkOverride,
            string stateDir,
            string profileFilePath,
            bool forceRetry)
        {
            if (_allowSampleFallback || !string.IsNullOrEmpty(_stateDirOverride)) return;
            if (_snapshot == null || _snapshot.TelemetryConsent == null || !_snapshot.TelemetryConsent.OptedIn) return;
            if (rawState == null || string.IsNullOrEmpty(stateDir)) return;
            if (StateService.GetBool(rawState, "simulated", false)) return;
            if (!string.Equals(StateService.GetString(rawState, "status", string.Empty), "COMPLETED", StringComparison.OrdinalIgnoreCase)) return;

            string key = BuildTelemetrySyncSessionKey(rawState, bclkOverride, profileFilePath);
            if (string.IsNullOrEmpty(key)) return;

            lock (_telemetrySyncLock)
            {
                if (forceRetry)
                {
                    _telemetrySubmittedKeys.Remove(key);
                }
                if (_telemetrySubmittedKeys.Contains(key))
                {
                    return;
                }
                _telemetrySubmittedKeys.Add(key);
            }

            ThreadPool.QueueUserWorkItem(delegate
            {
                try
                {
                    SiliconLotterySyncResult res = StateService.SubmitSiliconLotteryTelemetry(rawState, bclkOverride, stateDir, profileFilePath);
                    if (res != null && res.Ok && (res.StateUpdated || res.ProfileUpdated))
                    {
                        if (!IsDisposed && IsHandleCreated)
                        {
                            BeginInvoke((Action)delegate
                            {
                                if (!IsDisposed) RefreshData(false);
                            });
                        }
                    }
                }
                catch
                {
                }
            });
        }

        private void OnInstallToPcClicked(object sender, EventArgs e)
        {
            try
            {
                System.Diagnostics.ProcessStartInfo psi = new System.Diagnostics.ProcessStartInfo();
                psi.FileName = "https://github.com/NessDan/Undervolty/releases/latest";
                psi.UseShellExecute = true;
                using (System.Diagnostics.Process p = System.Diagnostics.Process.Start(psi))
                {
                }
                SetStatusMessage("Opened GitHub Releases to download Undervolty-Setup.msi.", DarkTheme.AccentCyan);
            }
            catch (Exception ex)
            {
                SetStatusMessage("Could not open Releases page: " + ex.Message, DarkTheme.AccentRed);
            }
        }

        private void OnCopyBiosClicked(object sender, EventArgs e)
        {
            if (_snapshot == null || _snapshot.State.Cores.Count == 0) return;
            string text = StateService.BuildBiosCopyText(_snapshot.State, _snapshot.BiosGuide);
            CopyToClipboardSafe(text);
            if (_btnCopyBios != null)
            {
                _btnCopyBios.ShowTransientFeedback("✓ Copied BIOS Values!", DarkTheme.AccentGreen, 1600);
            }
            SetStatusMessage("Copied per-core UEFI BIOS entry guide to clipboard.", DarkTheme.AccentGreen);
        }

        private void OnViewHistoryEntryClicked(object sender, HistoryCopyEventArgs e)
        {
            if (e == null || e.Entry == null) return;
            CpuIdentity liveCpu = (_snapshot != null) ? _snapshot.LiveCpu : null;
            SavedProfileEntry prof = StateService.BuildSavedProfileFromHistoryEntry(e.Entry, liveCpu);
            if (prof == null)
            {
                SetStatusMessage("Selected history entry has no per-core CO offsets to inspect.", DarkTheme.AccentAmber);
                return;
            }
            OpenProfileInspector(prof, true);
        }

        private void OnCopyHistoryBiosClicked(object sender, HistoryCopyEventArgs e)
        {
            if (e == null || e.Entry == null) return;
            StringBuilder sb = new StringBuilder();
            sb.AppendFormat(CultureInfo.InvariantCulture, "Undervolty Archived Tune — {0} ({1})\r\n", e.Entry.CpuName, e.Entry.ProfileName);
            sb.AppendFormat(CultureInfo.InvariantCulture, "Date: {0}  |  Avg CO: {1:F1}  |  Soak: {2:F2}h\r\n",
                StateService.FormatShortUtc(e.Entry.CompletedUtc), e.Entry.AvgFinalCo, e.Entry.SoakHours);
            sb.AppendLine("Per-Core CO Map: " + e.Entry.CoMap);
            CopyToClipboardSafe(sb.ToString());
            SetStatusMessage(string.Format(CultureInfo.InvariantCulture, "Copied {0} BIOS values ({1:F1} avg CO) to clipboard.", e.Entry.ProfileName, e.Entry.AvgFinalCo), DarkTheme.AccentGreen);
        }

        private void OnOpenOfflineReportClicked(object sender, EventArgs e)
        {
            string repDir = (_snapshot != null && !string.IsNullOrEmpty(_snapshot.ReportsDir))
                ? _snapshot.ReportsDir
                : Path.Combine(StateService.ResolveDataRoot(_repoRoot), "reports");
            string dashPath = Path.Combine(repDir, "dashboard.html");
            if (File.Exists(dashPath))
            {
                try
                {
                    System.Diagnostics.ProcessStartInfo psi = new System.Diagnostics.ProcessStartInfo();
                    psi.FileName = dashPath;
                    psi.UseShellExecute = true;
                    using (System.Diagnostics.Process p = System.Diagnostics.Process.Start(psi))
                    {
                    }
                }
                catch
                {
                }
            }
        }

        private void RunElevatedActionAsync(string scriptArgs, string busyMsg)
        {
            RunElevatedActionAsync(scriptArgs, busyMsg, null, null);
        }

        private void RunElevatedActionAsync(string scriptArgs, string busyMsg, Action onElevatedSuccess, Action onUiSuccess)
        {
            SetStatusMessage(busyMsg, DarkTheme.AccentCyan);
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err;
                bool ok = StateService.LaunchElevatedBootOverclock(_repoRoot, scriptArgs, true, out err);
                if (ok && onElevatedSuccess != null)
                {
                    try { onElevatedSuccess(); } catch { }
                }
                try
                {
                    if (!IsDisposed && IsHandleCreated)
                    {
                        BeginInvoke((Action)delegate
                        {
                            if (ok)
                            {
                                RefreshData(true);
                                if (onUiSuccess != null)
                                {
                                    onUiSuccess();
                                }
                                else
                                {
                                    bool startupOn = _snapshot != null && _snapshot.StartupAutoApplyEffective;
                                    SetStatusMessage(
                                        startupOn
                                            ? "Applied to live Ryzen SMU & updated Startup Auto-Apply."
                                            : "Applied to live Ryzen SMU (until reboot). Startup Auto-Apply is Off.",
                                        DarkTheme.AccentGreen);
                                }
                            }
                            else
                            {
                                SetStatusMessage(string.IsNullOrEmpty(err) ? "Action did not complete." : err, DarkTheme.AccentAmber);
                                RefreshData(false);
                            }
                        });
                    }
                }
                catch
                {
                }
            });
        }

        private void ShowTab1TransientBanner(string msg, Color color, int durationMs)
        {
            _tab1TransientBannerText = msg;
            _tab1TransientBannerColor = color;
            SetStatusMessage(msg, color);
            BindTab1();
            if (IsDisposed) return;
            if (_tab1BannerTimer == null)
            {
                _tab1BannerTimer = new System.Windows.Forms.Timer();
                _tab1BannerTimer.Tick += OnTab1BannerTimerTick;
            }
            _tab1BannerTimer.Stop();
            _tab1BannerTimer.Interval = Math.Max(500, durationMs);
            _tab1BannerTimer.Start();
        }

        private void OnTab1BannerTimerTick(object sender, EventArgs e)
        {
            _tab1TransientBannerText = null;
            StopAndDisposeTab1BannerTimer();
            if (!IsDisposed)
            {
                BindTab1();
            }
        }

        private void StopAndDisposeTab1BannerTimer()
        {
            if (_tab1BannerTimer != null)
            {
                _tab1BannerTimer.Stop();
                _tab1BannerTimer.Tick -= OnTab1BannerTimerTick;
                _tab1BannerTimer.Dispose();
                _tab1BannerTimer = null;
            }
        }

        private void SetStatusMessage(string msg, Color color)
        {
            _statusMessage = msg;
            _statusMessageColor = color;
            _hasCustomActionStatus = true;
            if (_lblFooterStatus != null)
            {
                _lblFooterStatus.Text = msg;
                _lblFooterStatus.ForeColor = color;
            }
        }

        private static void CopyToClipboardSafe(string text)
        {
            try
            {
                if (!string.IsNullOrEmpty(text))
                {
                    Clipboard.SetText(text);
                }
            }
            catch
            {
            }
        }

        public Bitmap RenderFullScreenshotBitmap()
        {
            bool wasVisible = Visible;
            FormStartPosition prevStart = StartPosition;
            Point prevLoc = Location;
            bool prevTaskbar = ShowInTaskbar;
            double prevOpacity = Opacity;

            try
            {
                if (!wasVisible)
                {
                    StartPosition = FormStartPosition.Manual;
                    Location = new Point(-32000, -32000);
                    ShowInTaskbar = false;
                    Opacity = 0.0;
                    Show();
                    Application.DoEvents();
                }

                _rootPanel.PerformLayout();
                Bitmap bmp = new Bitmap(_rootPanel.Width, _rootPanel.Height, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
                _rootPanel.DrawToBitmap(bmp, new Rectangle(0, 0, _rootPanel.Width, _rootPanel.Height));
                return bmp;
            }
            finally
            {
                if (!wasVisible)
                {
                    Hide();
                    Opacity = prevOpacity;
                    ShowInTaskbar = prevTaskbar;
                    StartPosition = prevStart;
                    Location = prevLoc;
                }
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_refreshTimer != null)
                {
                    _refreshTimer.Stop();
                    _refreshTimer.Dispose();
                }
                StopAndDisposeTab1BannerTimer();
                if (_ownedWindowIcon != null) _ownedWindowIcon.Dispose();
                if (_headerBoltBmp != null) _headerBoltBmp.Dispose();
                _brandTitleFont.Dispose();
                _brandSubFont.Dispose();
                _badgeFont.Dispose();
                _sectionTitleFont.Dispose();
                _bodyFont.Dispose();
                _smallFont.Dispose();
                _monoFont.Dispose();
                _btnFont.Dispose();
                _wizardTitleFont.Dispose();
                _wizardSubFont.Dispose();
                _wizardCtaFont.Dispose();
                _simpleHeroPctFont.Dispose();
            }
            base.Dispose(disposing);
        }
    }
}
