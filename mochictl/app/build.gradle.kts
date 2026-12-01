import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "dev.op15.control"
    compileSdk = 36

    // 本机 SDK 只有 36.1.0；不写的话 AGP 会去找默认的 35.0.0，
    // 然后去 dl.google.com 拉包（这个域名在这台机器上不通，会卡十分钟再失败）
    buildToolsVersion = "36.1.0"

    defaultConfig {
        applicationId = "dev.op15.control"
        minSdk = 33
        targetSdk = 36
        versionCode = 102
        versionName = "2.02"
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            // 自己签：debug 签名足够装到自己的手机上
            signingConfig = signingConfigs.getByName("debug")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        compose = true
    }

    packaging {
        resources.excludes += setOf("/META-INF/{AL2.0,LGPL2.1}")
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.04.01"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.ui:ui-tooling-preview")
    // 详情页概览 ⇄ 二级明细的推进转场（AnimatedContent）；mochi 内部用的是 implementation 依赖，不会传过来
    implementation("androidx.compose.animation:animation")
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("org.jetbrains.kotlinx:kotlinx-collections-immutable:0.5.2")
    implementation("androidx.documentfile:documentfile:1.1.0")

    // UI 组件库：iOS 风格动效 + G2 连续圆角 + AGSL 液态玻璃
    implementation("io.github.feice11:mochi-compose:0.3.0")
    implementation("io.github.feice11:mochi-icons:0.3.0")
}
