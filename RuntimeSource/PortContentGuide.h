#ifndef PORT_TO_IOS_CONTENT_GUIDE_H
#define PORT_TO_IOS_CONTENT_GUIDE_H

#import <UIKit/UIKit.h>

static inline UIColor *SCPortGuideRGB(uint32_t value) {
    return [UIColor colorWithRed:((value >> 16) & 255) / 255.0
                           green:((value >> 8) & 255) / 255.0
                            blue:(value & 255) / 255.0 alpha:1];
}

static inline UIColor *SCPortGuideColor(uint32_t light, uint32_t dark) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return SCPortGuideRGB(traits.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light);
    }];
}

static inline UIColor *SCPortGuideBackground(void) { return SCPortGuideColor(0xF5F8E9, 0x142A30); }
static inline UIColor *SCPortGuideSurface(void) { return SCPortGuideColor(0xFFFEF8, 0x203B43); }
static inline UIColor *SCPortGuideInk(void) { return SCPortGuideColor(0x173D4A, 0xE6F3E9); }
static inline UIColor *SCPortGuideMuted(void) { return SCPortGuideColor(0x526E70, 0xB3C9C6); }
static inline UIColor *SCPortGuideLine(void) { return SCPortGuideColor(0xA6BDB3, 0x4E7173); }
static inline UIColor *SCPortGuideGreen(void) { return SCPortGuideColor(0x235D3B, 0xB9ED91); }
static inline UIColor *SCPortGuideOnGreen(void) { return SCPortGuideColor(0xFFFEF8, 0x173D4A); }

static inline UIFont *SCPortGuideBrandFont(CGFloat size, UIFontTextStyle style) {
    UIFont *font = [UIFont fontWithName:@"BobaBaloo2-Bold" size:size];
    if (!font) font = [UIFont systemFontOfSize:size weight:UIFontWeightBold];
    return [[UIFontMetrics metricsForTextStyle:style] scaledFontForFont:font];
}

static inline UIFont *SCPortGuideFont(CGFloat size, UIFontWeight weight, UIFontTextStyle style) {
    NSString *face = weight >= UIFontWeightBold ? @"BobaBaloo2-Bold" : @"BobaBaloo2-SemiBold";
    UIFont *font = [UIFont fontWithName:face size:size];
    if (!font) font = [UIFont systemFontOfSize:size weight:weight];
    return [[UIFontMetrics metricsForTextStyle:style] scaledFontForFont:font];
}

@interface SCPortGuideWaveView : UIView
@end

@implementation SCPortGuideWaveView
- (void)drawRect:(CGRect)rect {
    [SCPortGuideColor(0xCBE7F3, 0x254C60) setFill];
    UIRectFill(rect);
    CGFloat h = CGRectGetHeight(rect), w = CGRectGetWidth(rect);
    NSArray<UIColor *> *colors = @[SCPortGuideColor(0xABD8CE, 0x387572),
                                    SCPortGuideColor(0xD1EAA6, 0x85B873),
                                    SCPortGuideColor(0xF5F8E9, 0x142A30)];
    CGFloat levels[] = {0.20, 0.42, 0.65};
    for (NSUInteger i = 0; i < colors.count; ++i) {
        CGFloat top = h - 54 + 54 * levels[i];
        UIBezierPath *wave = [UIBezierPath bezierPath];
        [wave moveToPoint:CGPointMake(0, top)];
        [wave addCurveToPoint:CGPointMake(w * 0.52, top + 4)
               controlPoint1:CGPointMake(w * 0.16, top - 10)
               controlPoint2:CGPointMake(w * 0.30, top + 21)];
        [wave addCurveToPoint:CGPointMake(w, top - 8)
               controlPoint1:CGPointMake(w * 0.76, top - 23)
               controlPoint2:CGPointMake(w * 0.89, top - 19)];
        [wave addLineToPoint:CGPointMake(w, h)];
        [wave addLineToPoint:CGPointMake(0, h)];
        [wave closePath];
        [colors[i] setFill];
        [wave fill];
    }
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self setNeedsDisplay];
}
@end

static inline NSString *SCPortGuideText(NSString *german, NSString *english) {
    NSString *language = NSLocale.preferredLanguages.firstObject;
    return [language.lowercaseString hasPrefix:@"en"] ? english : german;
}

@interface SCPortGuideDisclosureButton : UIButton
@property(nonatomic, weak) UIView *detailView;
@property(nonatomic, copy) NSString *sectionTitle;
@end
@implementation SCPortGuideDisclosureButton
@end

@interface SCPortGuideCardView : UIView
@end
@implementation SCPortGuideCardView
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    self.layer.borderColor = SCPortGuideLine().CGColor;
}
@end

// A UIKit-only help surface: presenting or dismissing it never starts the game,
// changes content references, imports files or touches saves. The host chooses
// when input should be suspended before calling PortContentGuidePresent.
@interface SCPortContentGuideController : UIViewController
@property(nonatomic) BOOL embeddedBase;
@property(nonatomic, strong) UIImageView *brandImage;
- (instancetype)initWithEmbeddedBase:(BOOL)embeddedBase;
@end

@implementation SCPortContentGuideController

- (instancetype)initWithEmbeddedBase:(BOOL)embeddedBase {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _embeddedBase = embeddedBase;
        self.title = SCPortGuideText(@"Dateien & Inhalte", @"Files & Content");
    }
    return self;
}

- (UILabel *)label:(NSString *)text style:(UIFontTextStyle)style secondary:(BOOL)secondary {
    UILabel *label = [UILabel new];
    label.text = text;
    label.numberOfLines = 0;
    label.font = [UIFont preferredFontForTextStyle:style];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = secondary ? SCPortGuideMuted() : SCPortGuideInk();
    if ([style isEqualToString:UIFontTextStyleTitle1] ||
        [style isEqualToString:UIFontTextStyleTitle2] ||
        [style isEqualToString:UIFontTextStyleHeadline]) {
        label.font = SCPortGuideFont([style isEqualToString:UIFontTextStyleTitle1] ? 27 : 20,
                                    UIFontWeightBold, style);
        label.accessibilityTraits |= UIAccessibilityTraitHeader;
    }
    return label;
}

- (UIView *)card:(NSString *)title paragraphs:(NSArray<NSString *> *)paragraphs {
    UIStackView *contents = [UIStackView new];
    contents.axis = UILayoutConstraintAxisVertical;
    contents.spacing = 12;
    [contents addArrangedSubview:[self label:title style:UIFontTextStyleHeadline secondary:NO]];
    if (paragraphs.count) {
        [contents addArrangedSubview:[self label:paragraphs.firstObject style:UIFontTextStyleBody secondary:NO]];
    }
    if (paragraphs.count > 1) {
        UIStackView *details = [UIStackView new];
        details.axis = UILayoutConstraintAxisVertical;
        details.spacing = 12;
        for (NSUInteger i = 1; i < paragraphs.count; ++i) {
            [details addArrangedSubview:[self label:paragraphs[i] style:UIFontTextStyleBody secondary:NO]];
        }
        details.hidden = YES;
        SCPortGuideDisclosureButton *toggle = [SCPortGuideDisclosureButton buttonWithType:UIButtonTypeSystem];
        toggle.detailView = details;
        toggle.sectionTitle = title;
        [toggle setTitle:SCPortGuideText(@"Details anzeigen", @"Show details") forState:UIControlStateNormal];
        toggle.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        toggle.titleLabel.adjustsFontForContentSizeCategory = YES;
        toggle.titleLabel.numberOfLines = 0;
        toggle.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
        toggle.contentEdgeInsets = UIEdgeInsetsMake(10, 0, 10, 0);
        toggle.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", title,
            SCPortGuideText(@"Details anzeigen", @"Show details")];
        toggle.accessibilityValue = SCPortGuideText(@"Geschlossen", @"Collapsed");
        [toggle.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        [toggle addTarget:self action:@selector(toggleDetails:) forControlEvents:UIControlEventTouchUpInside];
        [contents addArrangedSubview:toggle];
        [contents addArrangedSubview:details];
    }
    contents.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *card = [SCPortGuideCardView new];
    card.backgroundColor = SCPortGuideSurface();
    card.layer.cornerRadius = 22;
    card.layer.borderColor = SCPortGuideLine().CGColor;
    card.layer.borderWidth = 1.5;
    [card addSubview:contents];
    [NSLayoutConstraint activateConstraints:@[
        [contents.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20],
        [contents.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20],
        [contents.topAnchor constraintEqualToAnchor:card.topAnchor constant:20],
        [contents.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20]
    ]];
    return card;
}

- (void)toggleDetails:(SCPortGuideDisclosureButton *)button {
    BOOL opening = button.detailView.hidden;
    button.detailView.hidden = !opening;
    [button setTitle:opening ? SCPortGuideText(@"Details ausblenden", @"Hide details")
                             : SCPortGuideText(@"Details anzeigen", @"Show details")
           forState:UIControlStateNormal];
    button.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", button.sectionTitle,
        opening ? SCPortGuideText(@"Details ausblenden", @"Hide details")
                : SCPortGuideText(@"Details anzeigen", @"Show details")];
    button.accessibilityValue = opening ? SCPortGuideText(@"Geöffnet", @"Expanded")
                                        : SCPortGuideText(@"Geschlossen", @"Collapsed");
    UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, button);
}

- (NSString *)filesLocation {
    id name = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (![name isKindOfClass:NSString.class] || ![name length]) {
        name = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"];
    }
    if (![name isKindOfClass:NSString.class] || ![name length]) name = @"The Sims 4";
    NSString *device = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"iPad" : @"iPhone";
    return [NSString stringWithFormat:SCPortGuideText(@"Dateien → Durchsuchen → Auf meinem %@ → %@",
                                                     @"Files → Browse → On My %@ → %@"), device, name];
}

- (void)updateBrandImage {
    NSString *appearance = self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark ? @"dark" : @"light";
    NSString *name = [NSString stringWithFormat:@"sims-wordmark-%@@3x.png", appearance];
    NSString *path = [[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Brand"] stringByAppendingPathComponent:name];
    self.brandImage.image = [UIImage imageWithContentsOfFile:path];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self updateBrandImage];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = SCPortGuideBackground();
    self.view.tintColor = SCPortGuideGreen();
    self.navigationController.navigationBar.tintColor = SCPortGuideGreen();
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:SCPortGuideText(@"Fertig", @"Done") style:UIBarButtonItemStyleDone target:self action:@selector(closeGuide)];
    self.navigationItem.rightBarButtonItem.accessibilityHint = SCPortGuideText(
        @"Schließt die Anleitung und kehrt zum vorherigen Bildschirm zurück.",
        @"Closes the guide and returns to the previous screen.");

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:scroll];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [scroll.contentLayoutGuide.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
        [stack.centerXAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.centerXAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:8],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-20],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:780],
        [stack.widthAnchor constraintLessThanOrEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32]
    ]];
    NSLayoutConstraint *fillWidth = [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32];
    fillWidth.priority = UILayoutPriorityDefaultHigh;
    fillWidth.active = YES;

    SCPortGuideWaveView *header = [SCPortGuideWaveView new];
    header.layer.cornerRadius = 20;
    header.layer.masksToBounds = YES;
    UIStackView *intro = [UIStackView new];
    intro.axis = UILayoutConstraintAxisVertical;
    intro.spacing = 2;
    intro.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:intro];
    [NSLayoutConstraint activateConstraints:@[
        [intro.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:18],
        [intro.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-18],
        [intro.topAnchor constraintEqualToAnchor:header.topAnchor constant:10],
        [intro.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-45]
    ]];
    self.brandImage = [UIImageView new];
    self.brandImage.contentMode = UIViewContentModeScaleAspectFit;
    self.brandImage.accessibilityLabel = @"sims.";
    [self.brandImage.heightAnchor constraintEqualToConstant:34].active = YES;
    [self updateBrandImage];
    [intro addArrangedSubview:self.brandImage];
    [intro addArrangedSubview:[self label:SCPortGuideText(@"Deine Dateien. Dein Spiel.", @"Your files. Your game.")
                                            style:UIFontTextStyleTitle1 secondary:NO]];
    [stack addArrangedSubview:header];
    [stack addArrangedSubview:[self label:
        self.embeddedBase ? SCPortGuideText(
                              @"Grundspiel und ausgewählte Packs sind in dieser IPA. Weitere Packs kannst du später in Dateien ergänzen.",
                              @"The base game and selected packs are in this IPA. You can add more packs later in Files.")
                          : SCPortGuideText(
                              @"Diese Laufzeit-IPA enthält keine Spieldaten. Kopiere Data und gewünschte Packs deiner kompatiblen Mac-Installation über Dateien.",
                              @"This runtime IPA has no game data. Copy Data and the packs you want from your compatible Mac installation using Files.")
        style:UIFontTextStyleBody secondary:YES]];

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Dein Ordner auf diesem Gerät", @"Your folder on this device") paragraphs:@[
        [self filesLocation],
        SCPortGuideText(
            @"Hier liegen die Ordner Data, Delta und The Sims 4 Packs. „Documents“ ist nur der technische Name dieses Bereichs: Lege keinen zusätzlichen Documents- oder Contents-Ordner an.",
            @"The Data, Delta and The Sims 4 Packs folders go here. Documents is just the technical name for this location: do not create an extra Documents or Contents folder.")
    ]]];

    if (self.embeddedBase) {
        [stack addArrangedSubview:[self card:SCPortGuideText(@"Grundspiel ist bereits dabei", @"The base game is already included") paragraphs:@[
            SCPortGuideText(
                @"Du musst Data nicht kopieren. Das Grundspiel und die beim Export ausgewählten Packs sind bereits Teil der IPA.",
                @"You do not need to copy Data. The base game and the packs selected during export are already part of the IPA."),
            SCPortGuideText(
                @"Die sichtbaren Ordner in Dateien sind für spätere Ergänzungen. Eine zusätzliche Data-Kopie ersetzt die eingebauten Spieldaten nicht.",
                @"The folders visible in Files are for later additions. An extra copy of Data does not replace the game data built into the IPA.")
        ]]];
    } else {
        [stack addArrangedSubview:[self card:SCPortGuideText(@"1. Grundspiel auf dem Mac finden", @"1. Find the base game on your Mac") paragraphs:@[
            SCPortGuideText(
                @"Öffne im Finder das Kontextmenü von The Sims 4.app und wähle „Paketinhalt zeigen“. Öffne Contents → Data.",
                @"In Finder, open the context menu for The Sims 4.app and choose Show Package Contents. Open Contents → Data."),
            SCPortGuideText(
                @"Diese Port-Version benötigt die vollständigen Data-Dateien einer Sims-4-Mac-Installation der Spielversion 1.130.60.1230. Beim kleinen Laufzeit-IPA wird beim Export kein Mac-Ordner ausgewählt; die Spieldaten bleiben zum Spielen erforderlich.",
                @"This port requires the complete Data files from a Sims 4 Mac installation running game version 1.130.60.1230. Exporting the small runtime IPA does not require selecting a Mac folder; game data is still needed to play.")
        ]]];
        [stack addArrangedSubview:[self card:SCPortGuideText(@"2. Data auf das Gerät kopieren", @"2. Copy Data to your device") paragraphs:@[
            SCPortGuideText(
                @"Übertrage die Dateien, zum Beispiel über iCloud Drive oder AirDrop. Öffne in der Dateien-App den oben gezeigten App-Ordner.",
                @"Transfer the files, for example using iCloud Drive or AirDrop. In the Files app, open the app folder shown above."),
            SCPortGuideText(
                @"Kopiere den gesamten Inhalt des Mac-Ordners Data in den dortigen Ordner Data. Die Dateien gehören direkt hinein; vermeide einen zweiten Data-Ordner unter Data.",
                @"Copy everything inside the Mac's Data folder into the Data folder on your device. Place the files directly inside it; avoid creating another Data folder inside Data."),
            SCPortGuideText(
                @"Falls du ein ZIP übertragen hast, entpacke es zuerst und warte, bis alle Dateien vollständig auf dem Gerät verfügbar sind.",
                @"If you transferred a ZIP file, extract it first and wait until every file is fully available on the device.")
        ]]];
    }

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Packs ergänzen – jetzt oder später", @"Add packs now or later") paragraphs:@[
        SCPortGuideText(
            @"Das funktioniert mit beiden Exportarten. Beende das Spiel vor dem Kopieren vollständig.",
            @"This works with both export modes. Quit the game completely before copying files."),
        SCPortGuideText(
            @"Auf dem Mac liegt der vollständige Pack-Ordner im Ordner „The Sims 4 Packs“ neben der Spiel-App. Kopiere den gewünschten Unterordner in Dateien nach The Sims 4 Packs/<Pack-ID>.",
            @"On your Mac, the complete pack folder is inside The Sims 4 Packs, next to the game app. In Files, copy the pack's folder to The Sims 4 Packs/<Pack-ID>."),
        SCPortGuideText(
            @"Öffne außerdem The Sims 4.app → Paketinhalt zeigen → Contents → Delta. Kopiere den zugehörigen Delta-Unterordner in Dateien nach Delta/<Pack-ID>.",
            @"Also open The Sims 4.app → Show Package Contents → Contents → Delta. In Files, copy the matching Delta folder to Delta/<Pack-ID>."),
        SCPortGuideText(
            @"Beispiel: The Sims 4 Packs/EP01 und Delta/EP01. EP01 ist nur ein Beispiel; verwende in beiden Ordnern dieselbe Pack-ID.",
            @"For example: The Sims 4 Packs/EP01 and Delta/EP01. EP01 is only an example; use the same pack ID for both folders."),
        SCPortGuideText(
            @"Jedes zusätzliche Pack braucht beide vollständigen, zusammenpassenden Ordner für Spielversion 1.130.60.1230. Ein Delta-Ordner allein reicht nicht. Bereits in der IPA enthaltene Packs haben Vorrang; um sie zu ersetzen, erstelle eine neue IPA.",
            @"Every additional pack needs both complete, matching folders for game version 1.130.60.1230. A Delta folder alone is not enough. Packs already included in the IPA take priority; create a new IPA to replace them.")
    ]]];

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Nach dem Kopieren", @"After copying") paragraphs:@[
        SCPortGuideText(
            @"Warte, bis jede Übertragung abgeschlossen ist. Schließe die App im App-Umschalter und öffne sie neu. Die Inhalte werden beim nächsten Start geprüft.",
            @"Wait until every transfer finishes. Close the app in the App Switcher, then reopen it. The contents will be checked on the next launch."),
        SCPortGuideText(
            @"Falls Dateien fehlen oder nicht zusammenpassen, bleibt der Spielstart angehalten. Prüfe dann das genannte Pack und dessen Delta-Ordner; ein erneuter Start übernimmt erst den fertigen Stand.",
            @"If files are missing or do not match, the game will not start. Check the named pack and its Delta folder, finish copying, then restart to load the completed contents.")
    ]]];

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Neue Pack-Ordner werden erkannt", @"New pack folders are detected") paragraphs:@[
        SCPortGuideText(
            @"Du musst neue Packs nicht einzeln in der App eintragen. Unterstützte Pack-IDs werden beim nächsten Start aus den kopierten Ordnern erkannt; Kennung, Dateistruktur und Versionen müssen zusammenpassen.",
            @"You do not need to register each new pack in the app. Supported pack IDs are detected from the copied folders on the next launch; the ID, file structure and versions must match."),
        SCPortGuideText(
            @"Kennt die enthaltene Spielversion eine Pack-ID noch nicht oder verlangt das Pack eine andere Spielversion, zeigt die App den Grund an. Dafür brauchst du ein aktualisiertes, passendes Port-Profil.",
            @"If the included game version does not recognize a pack ID, or a pack requires a different game version, the app explains why. You will need an updated, compatible port profile."),
        SCPortGuideText(
            @"Für neue Packs ohne hinterlegtes Dateiinventar werden Struktur und Version geprüft. Kopiere deshalb immer die vollständigen Originalordner; diese Prüfung kann nicht jede ausgelassene Zusatzdatei erkennen.",
            @"For new packs without a recorded file inventory, the structure and version are checked. Always copy the complete original folders: this check cannot detect every missing additional file.")
    ]]];

    [stack addArrangedSubview:[self card:SCPortGuideText(@"Spielstände und Mods bleiben getrennt", @"Saves and mods stay separate") paragraphs:@[
        SCPortGuideText(
            @"Deine Spielstände liegen unter Electronic Arts/The Sims 4/saves, deine Mods unter Electronic Arts/The Sims 4/Mods. „Die Sims 4“ ist die deutsche Verknüpfung auf denselben Spielordner.",
            @"Your saves are in Electronic Arts/The Sims 4/saves, and your mods are in Electronic Arts/The Sims 4/Mods. Die Sims 4 is the German link to the same game folder."),
        SCPortGuideText(
            @"Ersetze diese Ordner beim Import von Data oder Packs nicht. Sichere vorhandene Spielstände, bevor du Inhalte entfernst oder austauschst.",
            @"Do not replace these folders when importing Data or packs. Back up existing saves before removing or replacing content.")
    ]]];

    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:SCPortGuideText(@"Verstanden – zurück", @"Got it — go back") forState:UIControlStateNormal];
    done.titleLabel.font = SCPortGuideFont(18, UIFontWeightBold, UIFontTextStyleHeadline);
    done.titleLabel.adjustsFontForContentSizeCategory = YES;
    done.titleLabel.numberOfLines = 0;
    done.titleLabel.textAlignment = NSTextAlignmentCenter;
    done.contentEdgeInsets = UIEdgeInsetsMake(14, 16, 14, 16);
    [done.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [done setTitleColor:SCPortGuideOnGreen() forState:UIControlStateNormal];
    done.backgroundColor = SCPortGuideGreen();
    done.layer.cornerRadius = 18;
    [done addTarget:self action:@selector(closeGuide) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:done];
}

- (void)closeGuide {
    [self dismissViewControllerAnimated:!UIAccessibilityIsReduceMotionEnabled() completion:nil];
}

@end

// Updating the text or presentation can intentionally show the guide once again.
#define SCPORT_GUIDE_REVISION 3

static inline NSString *SCPortGuideSeenKeyForVersions(NSString *build, NSString *version) {
    return [NSString stringWithFormat:@"PortContentGuide.Seen.%@.%@.r%u",
            build ?: @"unknown", version ?: @"unknown", SCPORT_GUIDE_REVISION];
}

static inline NSString *SCPortGuideSeenKey(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *build = [info[@"CFBundleVersion"] isKindOfClass:NSString.class] ? info[@"CFBundleVersion"] : @"unknown";
    NSString *version = [info[@"CFBundleShortVersionString"] isKindOfClass:NSString.class]
        ? info[@"CFBundleShortVersionString"] : @"unknown";
    return SCPortGuideSeenKeyForVersions(build, version);
}

// The caller passes the native host controller, including its pre-game recovery
// screen. Existing native modals are respected instead of replaced or dismissed.
static inline void SCPortGuidePresent(UIViewController *presenter, BOOL embeddedBase, BOOL onlyIfNeeded) {
    if (!NSThread.isMainThread) {
        __weak UIViewController *weakPresenter = presenter;
        dispatch_async(dispatch_get_main_queue(), ^{
            SCPortGuidePresent(weakPresenter, embeddedBase, onlyIfNeeded);
        });
        return;
    }
    UIWindow *window = presenter.view.window;
    if (!presenter || !window || window.hidden || !window.isKeyWindow || presenter.presentedViewController ||
        presenter.isBeingPresented || presenter.isBeingDismissed) return;
    NSString *seenKey = SCPortGuideSeenKey();
    if (onlyIfNeeded && [NSUserDefaults.standardUserDefaults boolForKey:seenKey]) return;
    SCPortContentGuideController *guide = [[SCPortContentGuideController alloc] initWithEmbeddedBase:embeddedBase];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:guide];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    navigation.preferredContentSize = CGSizeMake(780, 560);
    [presenter presentViewController:navigation animated:!UIAccessibilityIsReduceMotionEnabled() completion:^{
        if (navigation.presentingViewController == presenter && presenter.presentedViewController == navigation &&
            navigation.view.window == window && window.isKeyWindow && !window.hidden) {
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:seenKey];
        }
    }];
}

static inline void PortContentGuidePresent(UIViewController *presenter, BOOL embeddedBase) {
    SCPortGuidePresent(presenter, embeddedBase, NO);
}

static inline void PortContentGuidePresentIfNeeded(UIViewController *presenter, BOOL embeddedBase) {
    SCPortGuidePresent(presenter, embeddedBase, YES);
}

#endif
