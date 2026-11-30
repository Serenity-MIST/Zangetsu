package dev.akash.cs3engine.jvm

import org.objectweb.asm.ClassReader
import org.objectweb.asm.ClassVisitor
import org.objectweb.asm.ClassWriter
import org.objectweb.asm.MethodVisitor
import org.objectweb.asm.Opcodes
import java.io.File
import java.lang.reflect.InvocationTargetException
import java.security.MessageDigest
import java.util.zip.ZipEntry
import java.util.zip.ZipFile
import java.util.zip.ZipOutputStream
import kotlin.io.path.createTempDirectory
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/**
 * An extension built against a newer CloudStream, whose classes the Compose compiler gave a `$stable`
 * field, reads that field from the app's Plugin and the library's MainAPI (the AniWorld & Serienstream
 * extension: "Class com.lagradost.cloudstream3.plugins.Plugin does not have member field 'int $stable'").
 * The converter answers those reads with 0, and leaves the extension's own fields alone.
 */
class StableRewriteTest {
    private val fixture = File(javaClass.getResource("/SkyStreamTest.cs3")!!.toURI())
    private val plugin = "com/lagradost/cloudstream3/plugins/Plugin"
    private val mainApi = "com/lagradost/cloudstream3/MainAPI"
    private val own = "test/Stable"

    /** Whether [owner] is the test extension's own class, as the converter is told. */
    private fun isOwn(owner: String) = owner == own

    /** The test class's jar, as the previous cache version kept it, carried over by a conversion. */
    private fun carried(): File {
        val cacheRoot = createTempDirectory("d2j").toFile()
        val hash = MessageDigest.getInstance("SHA-256").digest(fixture.readBytes()).joinToString("") { "%02x".format(it) }
        val previous = File(cacheRoot, "v${Dex2Jar.CACHE_VERSION - 1}/$hash").apply { mkdirs() }
        ZipOutputStream(File(previous, "classes.jar").outputStream()).use { zip ->
            zip.putNextEntry(ZipEntry("$own.class"))
            zip.write(stable())
            zip.closeEntry()
        }
        File(previous, "meta.properties").writeText("dexClasses=1\njvmClasses=1\nfailedMethods=0\nconvertMs=1\ninterfaces=\n")
        return Dex2Jar.convert(fixture, cacheRoot).jar
    }

    /** Every static field test.Stable in [jar] reads, as owner.name:descriptor, in order. */
    private fun reads(jar: File): List<String> {
        val reads = mutableListOf<String>()
        val bytes = ZipFile(jar).use { zip -> zip.getInputStream(zip.getEntry("$own.class")).use { it.readBytes() } }
        ClassReader(bytes).accept(
            object : ClassVisitor(Opcodes.ASM9) {
                override fun visitMethod(access: Int, name: String?, descriptor: String?, signature: String?, exceptions: Array<out String>?) =
                    object : MethodVisitor(Opcodes.ASM9) {
                        override fun visitFieldInsn(opcode: Int, owner: String, name: String, descriptor: String) {
                            if (opcode == Opcodes.GETSTATIC) reads += "$owner.$name:$descriptor"
                        }
                    }
            },
            0,
        )
        return reads
    }

    @Test
    fun `only reads of the stability of a class the extension does not bring are answered here`() {
        assertTrue(Dex2Jar.isForeignStabilityRead(Opcodes.GETSTATIC, plugin, "\$stable", "I", ::isOwn))
        assertTrue(Dex2Jar.isForeignStabilityRead(Opcodes.GETSTATIC, mainApi, "\$stable", "I", ::isOwn))
        assertTrue(Dex2Jar.isForeignStabilityRead(Opcodes.GETSTATIC, "com/lagradost/api/Log", "\$stable", "I", ::isOwn))
        assertFalse(Dex2Jar.isForeignStabilityRead(Opcodes.PUTSTATIC, plugin, "\$stable", "I", ::isOwn), "only reads")
        assertFalse(Dex2Jar.isForeignStabilityRead(Opcodes.GETSTATIC, own, "\$stable", "I", ::isOwn), "the extension's own")
        assertFalse(Dex2Jar.isForeignStabilityRead(Opcodes.GETSTATIC, plugin, "other", "I", ::isOwn))
        assertFalse(Dex2Jar.isForeignStabilityRead(Opcodes.GETSTATIC, plugin, "\$stable", "J", ::isOwn))
    }

    @Test
    fun `the engine's Plugin has no stability field, so the extension's read fails unconverted`() {
        val raw = object : ClassLoader(javaClass.classLoader) {
            fun define(): Class<*> = stable().let { defineClass("test.Stable", it, 0, it.size) }
        }.define()
        val error = assertFailsWith<InvocationTargetException> { raw.getMethod("plugin").invoke(null) }
        assertTrue(error.targetException is NoSuchFieldError, "the tester's error: ${error.targetException}")
    }

    @Test
    fun `a converted extension reads 0 for the app's and library's stability and its own value for its own`() {
        val jar = carried()
        assertEquals(listOf("$own.\$stable:I"), reads(jar), "only the extension's own read is left")
        PluginClassLoader(jar, fixture, javaClass.classLoader, emptySet()).use { loader ->
            val stable = loader.loadClass("test.Stable")
            fun call(method: String): Any? = try {
                stable.getMethod(method).invoke(null)
            } catch (e: InvocationTargetException) {
                throw e.targetException
            }
            assertEquals(0, call("plugin"))
            assertEquals(0, call("mainApi"))
            assertEquals(7, call("own"))
        }
    }

    @Test
    fun `a freshly converted extension still loads its classes`() {
        // The fixture has no stability reads; converting it must still produce loadable classes.
        val result = Dex2Jar.convert(fixture, createTempDirectory("d2j").toFile())
        assertFalse(result.incomplete, "the test extension converts in full")
        assertTrue(result.jvmClasses > 0)
    }

    /**
     * `class test.Stable { static final int $stable = 7; static int plugin() { return Plugin.$stable; }
     * static int mainApi() { return MainAPI.$stable; } static int own() { return Stable.$stable; } }`,
     * as the Compose compiler writes such reads.
     */
    private fun stable(): ByteArray {
        val writer = ClassWriter(ClassWriter.COMPUTE_FRAMES or ClassWriter.COMPUTE_MAXS)
        writer.visit(Opcodes.V1_8, Opcodes.ACC_PUBLIC or Opcodes.ACC_SUPER, own, null, "java/lang/Object", null)
        writer.visitField(Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC or Opcodes.ACC_FINAL, "\$stable", "I", null, 7).visitEnd()
        for ((method, owner) in listOf("plugin" to plugin, "mainApi" to mainApi, "own" to own)) {
            writer.visitMethod(Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC, method, "()I", null, null).apply {
                visitCode()
                visitFieldInsn(Opcodes.GETSTATIC, owner, "\$stable", "I")
                visitInsn(Opcodes.IRETURN)
                visitMaxs(0, 0)
                visitEnd()
            }
        }
        writer.visitEnd()
        return writer.toByteArray()
    }
}
