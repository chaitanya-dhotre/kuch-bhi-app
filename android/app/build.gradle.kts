plugins {
    id("com.android.application")
    id("com.google.gms.google-services")
    id("kotlin-android")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    ndkVersion = "30.0.14904198"
    namespace = "com.chai.kuch_bhi"
    compileSdk = 36   // was 35

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }
    defaultConfig {
        applicationId = "com.chai.kuch_bhi"
        minSdk = flutter.minSdkVersion
        targetSdk = 35
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        multiDexEnabled = true
    }
    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("debug")
            isMinifyEnabled = false
            isShrinkResources = false
        }
        debug {
            isDebuggable = true
        }
    }
    // Signal P2: libkb_signal.so, built by cargoBuildArm64 below.
    sourceSets.getByName("main").jniLibs.srcDir(layout.buildDirectory.dir("rustJniLibs").get().asFile)
}

// Signal P2 (signal-protocol.md §1): the Rust library for arm64, with the NDK clang settings of
// the P0 spike. The build machine needs `rustup target add aarch64-linux-android`. No .so is
// committed; cargo's own cache makes an unchanged crate a no-op.
val cargoBuildArm64 by tasks.registering(Exec::class) {
    val crate = rootProject.file("../native/kb_signal")
    val bin = android.ndkDirectory.resolve("toolchains/llvm/prebuilt/linux-x86_64/bin")
    val clang = bin.resolve("aarch64-linux-android24-clang").path
    val built = crate.resolve("target/aarch64-linux-android/release/libkb_signal.so")
    val out = layout.buildDirectory.file("rustJniLibs/arm64-v8a/libkb_signal.so").get().asFile
    workingDir = crate
    commandLine("cargo", "build", "--release", "--target", "aarch64-linux-android")
    environment("CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER", clang)
    environment("CC_aarch64_linux_android", clang)
    environment("AR_aarch64_linux_android", bin.resolve("llvm-ar").path)
    inputs.dir(crate.resolve("src"))
    inputs.files(crate.resolve("Cargo.toml"), crate.resolve("Cargo.lock"))
    outputs.file(out)
    doLast { built.copyTo(out, overwrite = true) }
}
tasks.named("preBuild") { dependsOn(cargoBuildArm64) }

// Kotlin 2.4 turned android.kotlinOptions into an error.
kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

flutter {
    source = "../.."
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation("androidx.multidex:multidex:2.0.1")
}
