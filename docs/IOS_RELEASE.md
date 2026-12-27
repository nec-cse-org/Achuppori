# iOS release

iPhones install IPA files, not APKs. Building one needs macOS with Xcode, so this Windows laptop cannot do it. The iOS app uses the same Dart code and version as Android: student features only, no administrator screens and no About page. iPhones open the file picker directly; the camera scanner is Android only.

## Check that the iOS app builds

After `.github/workflows/ios.yml` is on `main`, open GitHub > Actions > iOS build > Run workflow. It produces `achuppori-unsigned.ipa`. iPhones reject it until it is signed, so use it only to confirm the build and its size.

## Release to iPhones

1. Join the Apple Developer Program with the college account (paid yearly).
2. Register the bundle ID `com.autonomous.printer.frontend` and create the app in App Store Connect.
3. On a Mac with Xcode and Flutter 3.47.5, open `frontend/ios/Runner.xcworkspace`. Under Runner > Signing & Capabilities, turn on automatic signing and select the team.
4. From `frontend`, run:

```sh
flutter pub get --enforce-lockfile
flutter build ipa --release --dart-define=BACKEND_URL=https://nec.edu.in/achuppori --dart-define=APP_RELEASE=ios-1.0.12
```

5. Upload `build/ios/ipa/*.ipa` with Apple's Transporter app.
6. Test through TestFlight, then submit for App Store review. Each upload needs a higher build number in `pubspec.yaml`.

Test on a real iPhone before release: sign-in and restart, file upload, UPI and card payment, receipt saving and order recovery. Razorpay offers UPI apps on iOS only in live mode.
