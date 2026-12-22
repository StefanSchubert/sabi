/*
 * Copyright (c) 2024 by Stefan Schubert under the MIT License (MIT).
 * See project LICENSE file for the detailed terms and conditions.
 */

package de.bluewhale.sabi.webclient.controller;

import de.bluewhale.sabi.exception.BusinessException;
import de.bluewhale.sabi.model.AquariumTo;
import de.bluewhale.sabi.model.MeasurementTo;
import de.bluewhale.sabi.model.ParameterTo;
import de.bluewhale.sabi.model.UnitTo;
import de.bluewhale.sabi.webclient.CDIBeans.UserSession;
import de.bluewhale.sabi.webclient.apigateway.MeasurementService;
import de.bluewhale.sabi.webclient.apigateway.TankService;
import de.bluewhale.sabi.webclient.utils.MessageUtil;
import jakarta.annotation.PostConstruct;
import jakarta.inject.Inject;
import jakarta.inject.Named;
import jakarta.validation.constraints.NotNull;
import lombok.Getter;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.web.context.annotation.RequestScope;

import java.io.Serializable;
import java.math.BigDecimal;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.List;
import java.util.Locale;

import static de.bluewhale.sabi.webclient.utils.PageRegister.MEASUREMENT_VIEW_PAGE;

/**
 * Controller for the Measurement View as shown in measureView.xhtml
 *
 * @author Stefan Schubert
 */
@Named
@RequestScope
@Slf4j
@Getter
public class MeasurementListView extends AbstractControllerTools implements Serializable  {

    private static final int MAX_RESULT_COUNT = 5;

    @Autowired
    MeasurementService measurementService;

    @Autowired
    TankService tankService;

    @Inject
    UserSession userSession;

    // View Modell
    private List<AquariumTo> tanks;     // nur aktive Tanks (für Dropdown beim Erfassen neuer Messungen)
    private List<AquariumTo> allTanks;  // alle Tanks inkl. inaktiver (für Namensauflösung in der Historienansicht)
    private List<UnitTo> knownUnits;
    private List<MeasurementTo> measurementsTakenByUser = Collections.emptyList();
    private MeasurementTo measurement = new MeasurementTo();

    /** Chart.js JSON for the last MAX_GRAPH_RECORDS measurements of the selected tank+unit (latest-trend view). */
    private String recentChartJson;

    @PostConstruct
    public void init() {
        // user should be able to choose from his tanks
        try {
            tanks = tankService.getUsersTanks(userSession.getSabiBackendToken());
            if (tanks.size() == 1) {
                // default selection if user has only one tank
                measurement.setAquariumId(tanks.get(0).getId());
            } else if (measurement.getAquariumId() == null) {
                // Re-entry from the menu: restore the tank the user last selected (spec 007,
                // issue "re-entry shows empty lists"). The ID is validated against the user's tanks.
                Long lastSelected = userSession.getLastSelectedTankId();
                if (lastSelected != null) {
                    for (AquariumTo tank : tanks) {
                        if (tank.getId().equals(lastSelected)) {
                            measurement.setAquariumId(lastSelected);
                            break;
                        }
                    }
                }
            }
            if (measurement.getAquariumId() == null) {
                // Fresh session (e.g. after re-login): fall back to the first tank (lowest ID)
                // so that existing data is shown instead of an empty placeholder.
                measurement.setAquariumId(firstTankId());
                userSession.setLastSelectedTankId(measurement.getAquariumId());
            }
        } catch (BusinessException e) {
            tanks = Collections.emptyList();
            log.error(e.getLocalizedMessage());
            MessageUtil.error("troubleMsg","common.token.expired.t",userSession.getLocale());
        }

        // All tanks incl. inactive - required to resolve tank names for historical measurements
        try {
            allTanks = tankService.getAllUsersTanks(userSession.getSabiBackendToken());
        } catch (BusinessException e) {
            allTanks = tanks; // Fallback: active tanks only
            log.warn("Could not load all tanks (incl. inactive) for name resolution: {}", e.getLocalizedMessage());
        }

        try {
            knownUnits = measurementService.getAvailableMeasurementUnits(userSession.getSabiBackendToken(),userSession.getLanguage());
        } catch (BusinessException e) {
            knownUnits = Collections.emptyList();
            log.error(e.getLocalizedMessage());
            MessageUtil.error("troubleMsg","common.token.expired.t",userSession.getLocale());
        }

        fetchUsersLatestMeasurements();

        // Initial "latest trend" chart for the (re)selected tank+unit pair, if any is selected yet.
        refreshRecentChart();

    }

    private void fetchUsersLatestMeasurements() {
        try {
            measurementsTakenByUser = measurementService.getMeasurementsTakenByUser(userSession.getSabiBackendToken(), MAX_RESULT_COUNT);
        } catch (BusinessException e) {
            measurementsTakenByUser = Collections.emptyList();
            log.error(e.getLocalizedMessage());
            MessageUtil.error("troubleMsg","common.token.expired.t",userSession.getLocale());
        }
    }

    /**
     * Rebuilds the "latest trend" chart for the tank/unit pair currently selected in the entry form.
     * Shows the last {@link AbstractControllerTools#MAX_GRAPH_RECORDS} measurements as a line chart
     * (same logic as the report page), including min/max threshold lines. Called after every save
     * and when the tank or unit selection changes, so the user always sees the current trend right
     * after recording a new value.
     */
    private void refreshRecentChart() {
        Long tankId = measurement.getAquariumId();
        Integer unitId = measurement.getUnitId();
        if (tankId == null || unitId == null || unitId == 0) {
            recentChartJson = null;
            return;
        }
        try {
            List<MeasurementTo> all = measurementService.getMeasurementsForUsersTankFilteredByUnit(
                    userSession.getSabiBackendToken(), tankId, unitId);
            if (all == null || all.isEmpty()) {
                recentChartJson = null;
                return;
            }

            // Ascending by measuredOn, then keep the newest MAX_GRAPH_RECORDS points.
            all.sort(Comparator.comparing(MeasurementTo::getMeasuredOn));
            List<MeasurementTo> recent = all.size() > MAX_GRAPH_RECORDS
                    ? all.subList(all.size() - MAX_GRAPH_RECORDS, all.size())
                    : all;

            List<BigDecimal> values = new ArrayList<>();
            List<String> labels = new ArrayList<>();
            for (MeasurementTo m : recent) {
                values.add(BigDecimal.valueOf(m.getMeasuredValue()));
                labels.add(m.getMeasuredOn().toLocalDate().format(DateTimeFormatter.ISO_LOCAL_DATE));
            }

            String seriesLabel = getUnitSignForId(unitId);
            // Same title convention as the report page ("Messdaten für <Tank>")
            String chartTitle = String.format(MessageUtil.getFromMessageProperties("reportview.chart.h", userSession.getLocale()),
                    getTankNameForId(tankId));
            recentChartJson = buildLineChartJson(values, labels, seriesLabel, true, chartTitle,
                    unitId, measurementService, userSession);
        } catch (BusinessException e) {
            log.error("Could not fetch measurements for chart, tank {} unit {}: {}", tankId, unitId, e.getMessage());
            recentChartJson = null;
        }
    }

    /**
     * Deterministic fallback selection: the tank with the lowest ID. The backend returns tanks
     * without a guaranteed order, so "first in list" would be non-deterministic.
     */
    private Long firstTankId() {
        return tanks.stream()
                .min(Comparator.comparing(AquariumTo::getId))
                .map(AquariumTo::getId)
                .orElse(null);
    }

    /** True when both a tank and a measurement unit are selected in the entry form (drives chart rendering). */
    public boolean hasChartSelection() {
        return measurement.getAquariumId() != null && measurement.getUnitId() != 0;
    }

    /**
     * Used to request the Unitsign, when all you have is a reference Id.
     *
     * @param unitId technical key of the Unit.
     * @return "N/A" if unitId is unknown
     */
    @NotNull
    public String getUnitSignForId(Integer unitId) {
        return getUnitSignForId(unitId,knownUnits);
    }

    /**
     * Used to request the TankName, when all you have is a reference Id.
     *
     * @param tankId technical key of the Tank.
     * @return "N/A" if tankId is unknown
     */
    @NotNull
    public String getTankNameForId(Long tankId) {
        return getTankNameForId(tankId, allTanks);
    }


    public String resetForm() {
        measurement = new MeasurementTo();
        return MEASUREMENT_VIEW_PAGE.getNavigationableAddress();
    }

    /**
     * AJAX listener for the tank selectOneMenu: persists the selected tank in the session so
     * that re-entering this view restores the user's selection (spec 007, issue: re-entry)
     * and refreshes the latest-trend chart for the new tank+unit pair.
     */
    public void onTankSelect() {
        userSession.setLastSelectedTankId(measurement.getAquariumId());
        refreshRecentChart();
    }

    /**
     * AJAX listener for the unit selectOneMenu: refreshes the latest-trend chart for the
     * newly selected measurement unit.
     */
    public void onUnitSelect() {
        refreshRecentChart();
    }

    public String save() {
        if (allDataProvided(measurement)) {
            userSession.setLastSelectedTankId(measurement.getAquariumId());
            try {
                measurementService.save(measurement, userSession.getSabiBackendToken());
                fetchUsersLatestMeasurements();
                // The chart in init() was built for the pre-save tank/unit pair (request-scope bean
                // is created before the form values are applied); rebuild it with the saved values
                // so the new measurement is visible in the trend immediately.
                refreshRecentChart();
                MessageUtil.info("submitState", "common.save.confirmation.t", userSession.getLocale());
            } catch (Exception e) {
                log.error("Couldn't save measurement {} {}",measurement, e);
                MessageUtil.error("submitState", "common.error.internal_server_problem.t", userSession.getLocale());
            }
        } else {
            MessageUtil.warn("troubleMsg", "common.incompleted_formdata.t", userSession.getLocale());
        }
        return MEASUREMENT_VIEW_PAGE.getNavigationableAddress();
    }

    private boolean allDataProvided(MeasurementTo measurement) {
        boolean result = true;
        if (measurement.getMeasuredOn() == null) result = false;
        if (measurement.getAquariumId() == null) result = false;
        if (measurement.getUnitId() == 0) result = false;
        log.debug("allDataProvided = {}, Object was {}",result,measurement);
        return result;
    }

    public void editMeasurement(MeasurementTo existingMeasurement) {
        measurement = existingMeasurement;
        // Switch the latest-trend chart to the tank+unit pair of the record being edited.
        refreshRecentChart();
    }

    public String getGetDescriptionFor(Integer unitId) {
        return getUnitDescriptionForId(unitId, knownUnits);
    }

    public String getGetThresholdInfoFor(Integer unitId) {
        String result = "";
        if (unitId != null && unitId != 0) {
            try {
                ParameterTo parameterTo = measurementService.getParameterFor(unitId, userSession.getLanguage(), userSession.getSabiBackendToken());
                Locale usersLocale = userSession.getLocale();
                if (parameterTo != null && usersLocale != null) {
                    result = String.format(usersLocale, "min = %.03f / max = %.03f", parameterTo.getMinThreshold(), parameterTo.getMaxThreshold());
                }
            } catch (Exception e) {
                log.warn("Could not resolve parameter info for unit {}", unitId);
            }
        }
        return result;
    }
}
