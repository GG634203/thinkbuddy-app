allprojects {
    // Legacy Flutter plugins declare their own `buildscript` blocks, and those
    // resolve against their own repository list rather than `repositories` below.
    // Mirror the same repositories there so their classpaths download reliably.
    buildscript {
        repositories {
            maven { url = uri("https://mirrors.cloud.tencent.com/nexus/repository/maven-public/") }
            maven { url = uri("https://repo.huaweicloud.com/repository/maven/") }

            google()
            mavenCentral()
        }
    }

    repositories {
        // Tencent Nexus public mirror proxies Maven Central and Google Maven.
        maven { url = uri("https://mirrors.cloud.tencent.com/nexus/repository/maven-public/") }
        // Huawei Cloud mirror as the second fallback.
        maven { url = uri("https://repo.huaweicloud.com/repository/maven/") }

        google()
        mavenCentral()
    }
}

val newBuildDir: Directory = rootProject.layout.buildDirectory.dir("../../build").get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// Flutter's integration_test plugin requests androidx.test:runner:1.2+.
// Dynamic versions query every repo's maven-metadata.xml; a Maven Central
// TLS/404 flake then fails the whole resolve even when Google Maven has it.
subprojects {
    configurations.configureEach {
        resolutionStrategy.eachDependency {
            if (requested.group == "androidx.test" && requested.name == "runner") {
                useVersion("1.5.2")
                because("pin past dynamic 1.2+ metadata fetch")
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
