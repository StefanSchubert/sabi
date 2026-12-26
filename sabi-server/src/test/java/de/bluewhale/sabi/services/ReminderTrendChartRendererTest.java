/*
 * Copyright (c) 2026 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.services;

import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;

import javax.imageio.ImageIO;
import java.awt.image.BufferedImage;
import java.io.ByteArrayInputStream;
import java.time.LocalDateTime;
import java.util.List;
import java.util.Locale;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * Pure renderer tests for the reminder email trend charts (sabi-69, block C) —
 * no Spring context, no database: AWT/ImageIO only.
 *
 * @author Stefan Schubert
 */
@Tag("DeveloperTest") // pure unit test: no Spring context, no database, no Docker
class ReminderTrendChartRendererTest {

    private static final byte[] PNG_MAGIC = {(byte) 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};

    @Test
    void renderPng_producesReadablePngWithExpectedDimensions() throws Exception {
        List<MeasurementReminderEmail.OverdueUnit.DataPoint> points = List.of(
                new MeasurementReminderEmail.OverdueUnit.DataPoint(LocalDateTime.of(2026, 12, 14, 8, 0), 7.5f),
                new MeasurementReminderEmail.OverdueUnit.DataPoint(LocalDateTime.of(2026, 12, 7, 8, 0), 6.5f),
                new MeasurementReminderEmail.OverdueUnit.DataPoint(LocalDateTime.of(2026, 11, 30, 8, 0), 5.5f));

        byte[] png = ReminderTrendChartRenderer.renderPng(points, "NO3 (mg/l) trend", Locale.GERMAN);

        assertArrayEquals(PNG_MAGIC, java.util.Arrays.copyOf(png, PNG_MAGIC.length), "PNG signature");
        BufferedImage image = ImageIO.read(new ByteArrayInputStream(png));
        assertEquals(ReminderTrendChartRenderer.WIDTH, image.getWidth());
        assertEquals(ReminderTrendChartRenderer.HEIGHT, image.getHeight());
    }

    @Test
    void renderPng_singlePointDoesNotThrow() {
        // Edge case: a unit that was measured exactly once — zero date span must not break the axis range.
        List<MeasurementReminderEmail.OverdueUnit.DataPoint> points = List.of(
                new MeasurementReminderEmail.OverdueUnit.DataPoint(LocalDateTime.of(2026, 12, 1, 9, 30), 4.2f));

        byte[] png = ReminderTrendChartRenderer.renderPng(points, "PO4 (mg/l) trend", Locale.ENGLISH);

        assertArrayEquals(PNG_MAGIC, java.util.Arrays.copyOf(png, PNG_MAGIC.length), "PNG signature");
    }

    @Test
    void renderPng_rejectsEmptyHistory() {
        assertThrows(IllegalArgumentException.class,
                () -> ReminderTrendChartRenderer.renderPng(List.of(), "title", Locale.ENGLISH));
    }
}
