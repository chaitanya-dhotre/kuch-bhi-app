# kuch bhi (app source)

The source code of the kuch bhi Android app, a private messaging app for a small group of friends. It is published so that anyone who has the app can rebuild it, as the AGPL-3.0 requires (the app links [libsignal](https://github.com/signalapp/libsignal)).

This repository holds the app only. The server is not included.

## Build

You need Flutter (stable), the Android SDK with NDK `30.0.14904198`, and Rust with the Android target:

```bash
rustup target add aarch64-linux-android
flutter pub get
flutter build apk --release --split-per-abi --target-platform android-arm64
```

The Gradle build compiles the Rust library in `native/kb_signal` and packs it into the APK.

## Licence

AGPL-3.0. See `LICENSE`.
